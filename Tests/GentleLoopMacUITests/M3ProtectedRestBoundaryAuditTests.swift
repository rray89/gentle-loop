#if DEBUG
import Foundation
import SQLite3
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("A15 boundary admission and receipt-position audit", .serialized) @MainActor
struct M3ProtectedRestBoundaryAuditTests {
    @Test("Begin Delay and re-protection require the current Rest window",
          arguments: ["before", "atEnd", "afterEnd", "reprotectAtEnd"])
    func beginDelayWindowAdmission(_ boundary: String) throws {
        let session = try M3ProtectedRestLabSession.openIsolated()
        defer { session.close() }
        if boundary == "reprotectAtEnd" {
            try session.signalProtectedApp()
            try session.signalOtherNonProtectedApp()
            try session.advanceClock(seconds: 5)
            let service = M3AskFirstRuntimeService(
                repository: session.repository, admission: M3ProtectedRestLabScenario.admission
            )
            let pending = try #require(try M3PendingPayload.current(in: session.snapshot.actionEvents))
            _ = try service.hidePending(expected: M3AskFirstPendingToken(pending), at: session.reading)
        }
        let before = try session.repository.loadSnapshot()
        let occurrence = try #require(before.plannedOccurrences.first {
            $0.occurrenceID == M3ProtectedRestLabScenario.protectedOccurrenceID
        })
        let at: Date
        switch boundary {
        case "before": at = occurrence.startsAt.addingTimeInterval(-1)
        case "afterEnd": at = occurrence.endsAt.addingTimeInterval(1)
        default: at = occurrence.endsAt
        }
        let command = try beginCommand(in: before, at: at)
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            _ = try session.repository.applyProtectedRestTransition(command: command)
        }
        #expect(try session.repository.loadSnapshot() == before)
        try session.reopenRepository()
        try session.repository.validate()
    }

    @Test("Away preserves every immutable Protected decision field",
          arguments: ["origin", "workday", "strategy", "firstDelay", "planRevision", "bundle"])
    func awayDecisionPreservation(_ corruption: String) throws {
        let session = try M3ProtectedRestLabSession.openIsolated(strategy: .autoStart)
        defer { session.close() }
        try session.signalProtectedApp()
        let beforeAway = try session.repository.loadSnapshot()
        session.clock.step(seconds: 1)
        try session.simulateAway(isActive: true)
        try session.reopenRepository()
        try session.repository.validate()
        let afterAway = try session.repository.loadSnapshot()
        let (command, receipt) = try lifecyclePair(in: afterAway)
        let transition = try #require(command.protectedRestTransition)
        let value = transition.replacement
        let workday = M3WorkdaySnapshot(
            ruleID: UUID(), ruleRevision: value.workday.ruleRevision,
            localDayKey: value.workday.localDayKey, startsAt: value.workday.startsAt,
            endsAt: value.workday.endsAt, timeZoneIdentifier: value.workday.timeZoneIdentifier
        )
        let changed = state(
            value,
            originID: corruption == "origin" ? UUID() : value.originExecutionID,
            workday: corruption == "workday" ? workday : value.workday,
            strategy: corruption == "strategy"
                ? .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes) : value.strategy,
            firstDelayedAt: corruption == "firstDelay"
                ? value.firstDelayedAt.addingTimeInterval(-1) : value.firstDelayedAt,
            planRevision: corruption == "planRevision" ? value.planRevision + 1 : value.planRevision,
            bundle: corruption == "bundle" ? "com.example.forged" : value.protectedBundleIdentifier
        )
        let changedCommand = lifecycle(command, transition: M3ProtectedRestStateTransition(
            expected: transition.expected, replacement: changed, eventID: transition.eventID
        ))
        try withIsolatedRepository(beforeAway) { repository in
            let before = try repository.loadSnapshot()
            #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
                _ = try repository.applyLifecycleBoundary(command: changedCommand)
            }
            #expect(try repository.loadSnapshot() == before)
        }
        try rewriteLifecycle(
            in: session, original: command, replacement: changedCommand,
            receipt: receipt, statePayload: changed
        )
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try session.reopenRepository()
        }
    }

    @Test("Historical Protected admission cannot follow an occurrence winner",
          arguments: ["askSkip", "duplicateIdleSuppression"])
    func priorOccurrenceWinner(_ source: String) throws {
        let session = try M3ProtectedRestLabSession.openIsolated(
            origin: source == "askSkip" ? .focus : .idle
        )
        defer { session.close() }
        let at: Date
        if source == "askSkip" {
            try session.offerAskFirstAtBoundary()
            let pending = try #require(try M3PendingPayload.current(in: session.snapshot.actionEvents))
            session.clock.step(seconds: 1)
            let service = M3AskFirstRuntimeService(
                repository: session.repository, admission: M3ProtectedRestLabScenario.admission
            )
            _ = try service.skipPending(expected: M3AskFirstPendingToken(pending), at: session.reading)
            at = session.now.addingTimeInterval(1)
        } else {
            try session.signalProtectedApp()
            try session.advanceClock(seconds: 30 * 60)
            at = session.now
        }
        try session.reopenRepository()
        try session.repository.validate()
        let baseline = try session.repository.loadSnapshot()
        let begin = try beginCommand(in: baseline, at: at)
        let withBegin = try appending(begin, to: baseline)
        let resolvingAt = source == "askSkip" ? at.addingTimeInterval(1) : at
        let resolving = try resolutionCommand(
            in: withBegin, at: resolvingAt,
            effect: source == "askSkip" ? .startRest(source: .restNowOverride) : .suppressAtIdleExpiry
        )
        let forged = try appending(resolving, to: withBegin)
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try CoreDataM3DataRepository.validateHistorySnapshot(forged)
        }
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try session.repository.install(forged)
        }
        #expect(try session.repository.loadSnapshot() == baseline)
    }

    @Test("Away cleanup reconstructs Protected pre-state even without its optional envelope",
          arguments: ["delayed", "released", "releasedWinner", "legacy"])
    func mandatoryAwayCleanup(_ scenario: String) throws {
        let session = try M3ProtectedRestLabSession.openIsolated()
        defer { session.close() }
        if scenario != "legacy" {
            try session.signalProtectedApp()
            if scenario != "delayed" {
                try session.signalOtherNonProtectedApp()
                try session.advanceClock(seconds: 5)
                if scenario == "releasedWinner" { try session.startReleasedAskRest() }
            }
        }
        session.clock.step(seconds: 1)
        try session.simulateAway(isActive: true)
        try session.reopenRepository()
        try session.repository.validate()
        let baseline = try session.repository.loadSnapshot()
        let (command, receipt) = try lifecyclePair(in: baseline)
        if scenario == "legacy" || scenario == "releasedWinner" {
            #expect(command.protectedRestTransition == nil)
            return
        }
        #expect(command.protectedRestTransition != nil)
        let omitted = lifecycle(command, transition: nil)
        let omittedReceipt = M3LifecycleBoundaryReceipt(
            endedExecutionID: receipt.endedExecutionID,
            activeExecutionID: receipt.activeExecutionID,
            lifecycleIntervalID: receipt.lifecycleIntervalID,
            sessionRevision: receipt.sessionRevision
        )
        try rewriteLifecycle(
            in: session, original: command, replacement: omitted,
            receipt: omittedReceipt, statePayload: nil
        )
        #expect(throws: M3DataRepositoryError.invalidProtectedRestTransition) {
            try session.reopenRepository()
        }
    }

    private func reading(at date: Date) -> ClockReading {
        ClockReading(wallTime: date, continuousTime: ContinuousClockReading(scopeID: UUID(), seconds: 1))
    }

    private func state(
        _ value: M3ProtectedRestState, generationID: UUID? = nil, revision: Int? = nil,
        updatedAt: Date? = nil, phase: M3ProtectedRestPhase? = nil,
        originID: UUID? = nil, workday: M3WorkdaySnapshot? = nil,
        strategy: M3ProtectedRestStrategy? = nil, firstDelayedAt: Date? = nil,
        planRevision: Int? = nil, bundle: String? = nil
    ) -> M3ProtectedRestState {
        M3ProtectedRestState(
            generationID: generationID ?? value.generationID, revision: revision ?? value.revision,
            occurrenceID: value.occurrenceID, planRevision: planRevision ?? value.planRevision,
            occurrenceStartsAt: value.occurrenceStartsAt, occurrenceEndsAt: value.occurrenceEndsAt,
            workday: workday ?? value.workday, originExecutionID: originID ?? value.originExecutionID,
            originKind: value.originKind, strategy: strategy ?? value.strategy,
            firstDelayedAt: firstDelayedAt ?? value.firstDelayedAt, updatedAt: updatedAt ?? value.updatedAt,
            protectedBundleIdentifier: bundle ?? value.protectedBundleIdentifier,
            protectionReason: value.protectionReason, phase: phase ?? value.phase
        )
    }

    private func beginCommand(in snapshot: M3DataSnapshot, at date: Date) throws -> M3ProtectedRestTransitionCommand {
        let runtime = try #require(snapshot.runtime)
        let origin = try #require(snapshot.actualIntervals.first { $0.endedAt == nil })
        let occurrence = try #require(snapshot.plannedOccurrences.first {
            $0.occurrenceID == M3ProtectedRestLabScenario.protectedOccurrenceID
        })
        let previous = try M3ProtectedRestState.current(in: snapshot.actionEvents)
        let reprotected = previous?.phase == .releasedToAsk
        let replacement = M3ProtectedRestState(
            generationID: reprotected ? previous!.generationID : UUID(),
            revision: (previous?.revision ?? -1) + 1,
            occurrenceID: occurrence.occurrenceID, planRevision: occurrence.planRevision,
            occurrenceStartsAt: occurrence.startsAt, occurrenceEndsAt: occurrence.endsAt,
            workday: try #require(origin.workdaySnapshot), originExecutionID: origin.executionID,
            originKind: origin.kind,
            strategy: reprotected ? previous!.strategy : .askFirst(topology: .asymmetric, retryDelay: .fiveMinutes),
            firstDelayedAt: reprotected ? previous!.firstDelayedAt : date, updatedAt: date,
            protectedBundleIdentifier: M3ProtectedRestLabScenario.protectedBundleIdentifier,
            protectionReason: previous?.protectionReason, phase: .delayed
        )
        return M3ProtectedRestTransitionCommand(
            operationID: UUID(), reading: reading(at: date), configurationToken: runtime.configuration.base64EncodedString(),
            expectedSessionRevision: runtime.sessionRevision, expectedExecutionID: origin.executionID,
            expectedProtectedState: previous, expectedPending: try M3PendingPayload.current(in: snapshot.actionEvents),
            effect: .beginDelay, replacementProtectedState: replacement
        )
    }

    private func resolutionCommand(
        in snapshot: M3DataSnapshot, at date: Date, effect: M3ProtectedRestTransitionEffect
    ) throws -> M3ProtectedRestTransitionCommand {
        let runtime = try #require(snapshot.runtime)
        let previous = try #require(try M3ProtectedRestState.current(in: snapshot.actionEvents))
        let opening: M3ActualInterval?
        if case .startRest = effect {
            opening = M3ActualInterval(
                executionID: UUID(), kind: .rest, startedAt: date, endedAt: nil,
                plannedOccurrenceID: previous.occurrenceID, reasonCode: "m3.protectedRest.restNow",
                workdaySnapshot: previous.workday
            )
        } else { opening = nil }
        return M3ProtectedRestTransitionCommand(
            operationID: UUID(), reading: reading(at: date), configurationToken: runtime.configuration.base64EncodedString(),
            expectedSessionRevision: runtime.sessionRevision, expectedExecutionID: previous.originExecutionID,
            expectedProtectedState: previous, expectedPending: try M3PendingPayload.current(in: snapshot.actionEvents),
            effect: effect, replacementProtectedState: state(previous, revision: previous.revision + 1, updatedAt: date, phase: .resolved),
            openingActual: opening
        )
    }

    /// Builds contradictory but structurally complete history envelopes for the
    /// repository's import/reopen validator; it does not bypass that validator.
    private func appending(_ command: M3ProtectedRestTransitionCommand, to snapshot: M3DataSnapshot) throws -> M3DataSnapshot {
        let value = command.replacementProtectedState
        let runtime = try #require(snapshot.runtime)
        let closes = command.openingActual != nil
        var actuals = snapshot.actualIntervals
        if closes {
            actuals = actuals.map { actual in
                guard actual.executionID == command.expectedExecutionID else { return actual }
                return M3ActualInterval(
                    executionID: actual.executionID, kind: actual.kind, startedAt: actual.startedAt,
                    endedAt: command.reading.wallTime, plannedOccurrenceID: actual.plannedOccurrenceID,
                    provenanceKind: actual.provenanceKind, provenancePayload: actual.provenancePayload,
                    reasonCode: actual.reasonCode, evidencePayload: actual.evidencePayload, workdaySnapshot: actual.workdaySnapshot
                )
            }
            actuals.append(command.openingActual!)
        }
        let result = M3ProtectedRestTransitionReceipt(
            endedExecutionID: closes ? command.expectedExecutionID : nil,
            activeExecutionID: command.openingActual?.executionID ?? command.expectedExecutionID,
            sessionRevision: command.expectedSessionRevision + 1, generationID: value.generationID,
            protectedRevision: value.revision, protectedStateEventID: command.stateEventID,
            pendingEventID: nil, pendingRevision: nil, outcomeEventID: command.outcomeEventID
        )
        var events = snapshot.actionEvents + [M3ActionEvent(
            eventID: command.stateEventID, idempotencyKey: command.stateEventID,
            occurredAt: command.reading.wallTime, kind: M3ProtectedRestState.eventKind,
            payload: try JSONEncoder().encode(value)
        )]
        if let outcomeID = command.outcomeEventID {
            let outcome = M3ProtectedRestOutcomeEvent(
                generationID: value.generationID, occurrenceID: value.occurrenceID, planRevision: value.planRevision,
                occurrenceStartsAt: value.occurrenceStartsAt, occurrenceEndsAt: value.occurrenceEndsAt,
                originExecutionID: value.originExecutionID, originKind: value.originKind, workday: value.workday,
                kind: closes ? .started : .suppressedByProtectedApp, resolvedAt: command.reading.wallTime,
                startSource: closes ? .restNowOverride : nil, startedExecutionID: command.openingActual?.executionID
            )
            events.append(M3ActionEvent(
                eventID: outcomeID, idempotencyKey: outcomeID, occurredAt: command.reading.wallTime,
                kind: M3ProtectedRestOutcomeEvent.eventKind, payload: try JSONEncoder().encode(outcome)
            ))
        }
        return M3DataSnapshot(
            plannedOccurrences: snapshot.plannedOccurrences, actualIntervals: actuals,
            runtime: M3RuntimeState(deviceID: runtime.deviceID, configuration: runtime.configuration,
                session: runtime.session, onboarding: runtime.onboarding,
                activeExecutionID: result.activeExecutionID, sessionRevision: result.sessionRevision),
            quarantine: snapshot.quarantine, planDocuments: snapshot.planDocuments, reminderDocuments: snapshot.reminderDocuments,
            actionReceipts: snapshot.actionReceipts + [M3ActionReceipt(operationID: command.operationID,
                requestData: try JSONEncoder().encode(command), resultData: try JSONEncoder().encode(result))],
            lifecycleIntervals: snapshot.lifecycleIntervals, actionEvents: events, deviceIdentities: snapshot.deviceIdentities,
            retentionState: snapshot.retentionState, planProposals: snapshot.planProposals
        )
    }

    private func lifecyclePair(in snapshot: M3DataSnapshot) throws -> (M3LifecycleBoundaryCommand, M3LifecycleBoundaryReceipt) {
        for receipt in snapshot.actionReceipts {
            if let command = try? JSONDecoder().decode(M3LifecycleBoundaryCommand.self, from: receipt.requestData) {
                return (command, try JSONDecoder().decode(M3LifecycleBoundaryReceipt.self, from: receipt.resultData))
            }
        }
        throw M3DataRepositoryError.invalidLifecycleInterval
    }

    private func lifecycle(_ command: M3LifecycleBoundaryCommand, transition: M3ProtectedRestStateTransition?) -> M3LifecycleBoundaryCommand {
        M3LifecycleBoundaryCommand(
            operationID: command.operationID, eventID: command.eventID, eventStreamID: command.eventStreamID,
            eventOrder: command.eventOrder, sourceEventID: command.sourceEventID, sourceEventStreamID: command.sourceEventStreamID,
            sourceEventOrder: command.sourceEventOrder, reading: command.reading, configurationToken: command.configurationToken,
            kind: command.kind, activeReasons: command.activeReasons, expectedSessionRevision: command.expectedSessionRevision,
            expectedExecutionID: command.expectedExecutionID, expectedLifecycleIntervalID: command.expectedLifecycleIntervalID,
            actualMutation: command.actualMutation, lifecycleMutation: command.lifecycleMutation,
            pendingTransition: command.pendingTransition, protectedRestTransition: transition
        )
    }

    private func withIsolatedRepository(_ snapshot: M3DataSnapshot, body: (CoreDataM3DataRepository) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/private/tmp/gl-a15-boundary-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "test.sqlite"))
        defer { try? repository.shutdown() }
        try repository.install(snapshot)
        try body(repository)
    }

    private func rewriteLifecycle(
        in session: M3ProtectedRestLabSession, original: M3LifecycleBoundaryCommand,
        replacement: M3LifecycleBoundaryCommand, receipt: M3LifecycleBoundaryReceipt,
        statePayload: M3ProtectedRestState?
    ) throws {
        var database: OpaquePointer?
        guard sqlite3_open_v2(session.storePath, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database else {
            throw M3DataRepositoryError.storeUnavailable
        }
        defer { sqlite3_close(database) }
        guard sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw M3DataRepositoryError.storeUnavailable }
        do {
            var query: OpaquePointer?
            guard sqlite3_prepare_v2(database, "SELECT Z_PK, ZREQUESTDATA FROM ZM3ACTIONRECEIPT", -1, &query, nil) == SQLITE_OK,
                  let query else { throw M3DataRepositoryError.storeUnavailable }
            defer { sqlite3_finalize(query) }
            var receiptRow: Int64?
            while sqlite3_step(query) == SQLITE_ROW {
                if let data = data(query, column: 1),
                   let command = try? JSONDecoder().decode(M3LifecycleBoundaryCommand.self, from: data),
                   command.operationID == original.operationID { receiptRow = sqlite3_column_int64(query, 0); break }
            }
            guard let receiptRow, let interrupted = original.protectedRestTransition?.replacement else {
                throw M3DataRepositoryError.invalidProtectedRestTransition
            }
            try blob(database, table: "ZM3ACTIONRECEIPT", column: "ZREQUESTDATA", row: receiptRow, value: JSONEncoder().encode(replacement))
            try blob(database, table: "ZM3ACTIONRECEIPT", column: "ZRESULTDATA", row: receiptRow, value: JSONEncoder().encode(receipt))
            var stateQuery: OpaquePointer?
            guard sqlite3_prepare_v2(database, "SELECT Z_PK, ZPAYLOAD FROM ZM3ACTIONEVENT WHERE ZKIND = 'm3.protectedRest.state.v1'", -1, &stateQuery, nil) == SQLITE_OK,
                  let stateQuery else { throw M3DataRepositoryError.storeUnavailable }
            defer { sqlite3_finalize(stateQuery) }
            var stateRow: Int64?
            while sqlite3_step(stateQuery) == SQLITE_ROW {
                if let data = data(stateQuery, column: 1),
                   let state = try? JSONDecoder().decode(M3ProtectedRestState.self, from: data), state == interrupted {
                    stateRow = sqlite3_column_int64(stateQuery, 0); break
                }
            }
            guard let stateRow else { throw M3DataRepositoryError.invalidProtectedRestTransition }
            if let statePayload {
                try blob(database, table: "ZM3ACTIONEVENT", column: "ZPAYLOAD", row: stateRow, value: JSONEncoder().encode(statePayload))
            } else {
                guard sqlite3_exec(database, "DELETE FROM ZM3ACTIONEVENT WHERE Z_PK = \(stateRow)", nil, nil, nil) == SQLITE_OK else {
                    throw M3DataRepositoryError.storeUnavailable
                }
            }
            guard sqlite3_exec(database, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw M3DataRepositoryError.storeUnavailable }
        } catch {
            _ = sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func blob(_ db: OpaquePointer, table: String, column: String, row: Int64, value: Data) throws {
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE \(table) SET \(column) = ? WHERE Z_PK = ?", -1, &query, nil) == SQLITE_OK,
              let query else { throw M3DataRepositoryError.storeUnavailable }
        defer { sqlite3_finalize(query) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let bound = value.withUnsafeBytes { sqlite3_bind_blob(query, 1, $0.baseAddress, Int32($0.count), transient) }
        guard bound == SQLITE_OK, sqlite3_bind_int64(query, 2, row) == SQLITE_OK,
              sqlite3_step(query) == SQLITE_DONE, sqlite3_changes(db) == 1 else { throw M3DataRepositoryError.storeUnavailable }
    }

    private func data(_ query: OpaquePointer, column: Int32) -> Data? {
        let count = sqlite3_column_bytes(query, column)
        guard count > 0, let pointer = sqlite3_column_blob(query, column) else { return nil }
        return Data(bytes: pointer, count: Int(count))
    }
}
#endif
