#if DEBUG
import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M3-A11 manual actions and Rest extension Lab") @MainActor
struct M3ManualActionLabTests {
    @Test("fixture demonstrates bound actions, skipped covered blocks, temporary Rest, cap, and tracking end")
    func completeLabWorkflow() throws {
        let session = try M3ManualActionsLabSession.openIsolated()
        defer { session.close() }

        let originalOccurrences = session.snapshot.plannedOccurrences
        let originalPlanDocument = try #require(session.snapshot.planDocuments.first)
        let originalPlan = try JSONDecoder().decode(
            SelectedDayPlan.self,
            from: originalPlanDocument.payload
        )
        let start = M3ManualActionLabScenario.workdayStart
        #expect(session.now == start)
        #expect(session.canStartFocusNow)
        #expect(session.canStartRestNow)

        try session.startFocusNow()
        let focusA = try #require(session.currentActual)
        #expect(focusA.kind == .focus)
        #expect(focusA.plannedOccurrenceID == M3ManualActionLabScenario.focusAID)
        #expect(!session.canStartFocusNow)
        #expect(session.canStartRestNow)

        try session.stepClock(seconds: 10 * 60)
        let restA = try #require(session.currentActual)
        #expect(session.now == start.addingTimeInterval(10 * 60))
        #expect(restA.kind == .rest)
        #expect(restA.plannedOccurrenceID == M3ManualActionLabScenario.restAID)
        #expect(!session.canStartRestNow)
        let restAExecutionID = restA.executionID
        #expect(session.availableExtensions == Set([60, 5 * 60]))

        for index in 0..<3 {
            try session.extendRest(bySeconds: 5 * 60)
            let current = try #require(session.currentActual)
            #expect(current.executionID == restAExecutionID)
            #expect(current.endedAt == nil)
            #expect(current.kind == .rest)
            #expect(session.currentExtension?.totalSeconds == (index + 1) * 5 * 60)
        }
        #expect(session.availableExtensions.isEmpty)
        #expect(session.extensionDeadline == start.addingTimeInterval(28 * 60))
        try session.advanceToNextBoundary()

        let focusC = try #require(session.currentActual)
        #expect(session.now == start.addingTimeInterval(28 * 60))
        #expect(focusC.kind == .focus)
        #expect(focusC.plannedOccurrenceID == M3ManualActionLabScenario.focusCID)
        #expect(focusC.executionID != restAExecutionID)
        #expect(!session.executionHistory.contains {
            $0.plannedOccurrenceID == M3ManualActionLabScenario.focusBID
                || $0.plannedOccurrenceID == M3ManualActionLabScenario.restBID
        })

        try session.stepClock(seconds: 1)
        try session.startRestNow()
        let temporaryRest = try #require(session.currentActual)
        #expect(temporaryRest.kind == .rest)
        #expect(temporaryRest.plannedOccurrenceID == nil)
        #expect(session.canEndTemporary)
        try session.stepClock(seconds: 1)
        try session.endTemporary()
        #expect(session.currentActual?.kind == .idle)

        try session.stepClock(seconds: 10 * 60 - 2)
        let restC = try #require(session.currentActual)
        #expect(session.now == start.addingTimeInterval(38 * 60))
        #expect(restC.kind == .rest)
        #expect(restC.plannedOccurrenceID == M3ManualActionLabScenario.restCID)
        #expect(session.availableExtensions == Set([60]))
        try session.extendRest(bySeconds: 60)
        #expect(session.currentActual?.executionID == restC.executionID)
        #expect(session.extensionDeadline == M3ManualActionLabScenario.workdayEnd)
        #expect(session.availableExtensions.isEmpty)

        try session.advanceToNextBoundary()
        #expect(session.now == M3ManualActionLabScenario.workdayEnd)
        #expect(session.currentActual == nil)
        #expect(session.snapshot.runtime?.activeExecutionID == nil)
        #expect(session.executionHistory.last?.endedAt == M3ManualActionLabScenario.workdayEnd)
        #expect(session.snapshot.plannedOccurrences == originalOccurrences)
        let finalPlanDocument = try #require(session.snapshot.planDocuments.first)
        let finalPlan = try JSONDecoder().decode(
            SelectedDayPlan.self,
            from: finalPlanDocument.payload
        )
        #expect(finalPlanDocument.dateKey == originalPlanDocument.dateKey)
        #expect(finalPlan.revision == originalPlan.revision)
        #expect(finalPlan.blocks == originalPlan.blocks)
        #expect(finalPlan.tombstonedBlockIDs == originalPlan.tombstonedBlockIDs)
    }

    @Test("Rest extensions roll back atomically and replay the same durable receipt after reopen")
    func extensionTransactionAndReplay() throws {
        let fixture = try A11RepositoryFixture()
        defer { fixture.remove() }
        let service = try fixture.installOpenRest()
        let rest = try #require(fixture.repository.loadSnapshot().actualIntervals.first {
            $0.endedAt == nil
        })
        let command = try service.prepareRestExtension(
            by: 60,
            operationID: a11ID(100),
            at: M3ManualActionLabScenario.workdayStart.addingTimeInterval(10 * 60)
        )
        let staleBoundaryAction = try service.prepare(
            .syncTrackedState(
                target: .focus,
                plannedOccurrenceID: M3ManualActionLabScenario.focusBID
            ),
            operationID: a11ID(101),
            at: M3ManualActionLabScenario.workdayStart.addingTimeInterval(13 * 60),
            executionID: a11ID(102)
        )
        let before = try fixture.repository.loadSnapshot()

        fixture.repository.failNextRestExtensionForTesting()
        #expect(throws: M3DataRepositoryError.storeUnavailable) {
            try service.applyRestExtension(command)
        }
        #expect(try fixture.repository.loadSnapshot() == before)

        let first = try service.applyRestExtension(command)
        #expect(first.operationID == command.operationID)
        let inspected = try service.inspect()
        #expect(inspected.lastAction?.id == a11ID(12))
        #expect(inspected.lastAction?.targetKind == .rest)
        try fixture.repository.validate()
        let persisted = try fixture.repository.loadSnapshot()
        let extensionReceipt = try #require(persisted.actionReceipts.first {
            $0.operationID == command.operationID
        })
        var malformedRequest = try #require(
            JSONSerialization.jsonObject(with: extensionReceipt.requestData) as? [String: Any]
        )
        malformedRequest["version"] = 0
        let malformedData = try JSONSerialization.data(
            withJSONObject: malformedRequest,
            options: [.sortedKeys]
        )
        let malformedSnapshot = M3DataSnapshot(
            plannedOccurrences: persisted.plannedOccurrences,
            actualIntervals: persisted.actualIntervals,
            runtime: persisted.runtime,
            quarantine: persisted.quarantine,
            planDocuments: persisted.planDocuments,
            reminderDocuments: persisted.reminderDocuments,
            actionReceipts: persisted.actionReceipts.map {
                $0.operationID == command.operationID
                    ? M3ActionReceipt(
                        operationID: $0.operationID,
                        requestData: malformedData,
                        resultData: $0.resultData
                    )
                    : $0
            },
            lifecycleIntervals: persisted.lifecycleIntervals,
            actionEvents: persisted.actionEvents,
            deviceIdentities: persisted.deviceIdentities,
            retentionState: persisted.retentionState,
            planProposals: persisted.planProposals
        )
        #expect(throws: M3DataRepositoryError.invalidRestExtension) {
            try M3RuntimeActionService.inspect(snapshot: malformedSnapshot)
        }
        #expect(throws: M3DataRepositoryError.staleRuntimeAction) {
            try service.apply(staleBoundaryAction)
        }
        #expect(try fixture.repository.loadSnapshot().actionEvents.filter {
            $0.kind == M3RestExtensionCommand.eventKind
        }.count == 1)

        try fixture.reopen()
        let reopenedService = a11Service(repository: fixture.repository)
        #expect(try reopenedService.inspect().currentExecutionID == rest.executionID)
        #expect(try reopenedService.restExtensionProgress(for: rest.executionID)?.totalSeconds == 60)
        #expect(try reopenedService.applyRestExtension(command) == first)
        #expect(try reopenedService.inspect().lastAction?.id == a11ID(12))
        try fixture.repository.validate()
        #expect(try fixture.repository.loadSnapshot().actionEvents.filter {
            $0.kind == M3RestExtensionCommand.eventKind
        }.count == 1)

        let changedReplay = M3RestExtensionCommand(
            operationID: command.operationID,
            executionID: command.executionID,
            actualStartedAt: command.actualStartedAt,
            plannedOccurrenceID: command.plannedOccurrenceID,
            workday: command.workday,
            configurationToken: command.configurationToken,
            at: command.at.addingTimeInterval(1),
            addedSeconds: command.addedSeconds,
            previousOperationID: command.previousOperationID,
            previousTotalSeconds: command.previousTotalSeconds,
            previousEffectiveEndAt: command.previousEffectiveEndAt,
            baseEndAt: command.baseEndAt,
            totalSeconds: command.totalSeconds,
            effectiveEndAt: command.effectiveEndAt
        )
        #expect(throws: M3DataRepositoryError.duplicateOperationID) {
            try reopenedService.applyRestExtension(changedReplay)
        }
    }

    @Test("a Rest extension reaching the next planned Rest starts a new execution there")
    func exactRestBoundaryCreatesNewExecution() throws {
        let session = try M3ManualActionsLabSession.openIsolated()
        defer { session.close() }
        let start = M3ManualActionLabScenario.workdayStart

        try session.startFocusNow()
        try session.stepClock(seconds: 10 * 60)
        let restA = try #require(session.currentActual)
        let restAExecutionID = restA.executionID
        try session.extendRest(bySeconds: 5 * 60)
        #expect(session.extensionDeadline == start.addingTimeInterval(18 * 60))
        try session.advanceToNextBoundary()

        let restB = try #require(session.currentActual)
        #expect(restB.kind == .rest)
        #expect(restB.plannedOccurrenceID == M3ManualActionLabScenario.restBID)
        #expect(restB.executionID != restAExecutionID)
        #expect(restB.startedAt == start.addingTimeInterval(18 * 60))
        #expect(session.executionHistory.first(where: {
            $0.executionID == restAExecutionID
        })?.endedAt == restB.startedAt)
        #expect(session.currentExtension == nil)
        #expect(session.availableExtensions == Set([60, 5 * 60]))
    }

    @Test("Rest Now five seconds before Rest A binds once through its boundary")
    func earlyManualRestBindsToUpcomingOccurrence() throws {
        let session = try M3ManualActionsLabSession.openIsolated()
        defer { session.close() }
        let start = M3ManualActionLabScenario.workdayStart

        try session.startFocusNow()
        try session.stepClock(seconds: 9 * 60 + 55)
        #expect(session.now == start.addingTimeInterval(9 * 60 + 55))
        #expect(session.canStartRestNow)

        try session.startRestNow()
        let earlyRest = try #require(session.currentActual)
        #expect(earlyRest.kind == .rest)
        #expect(earlyRest.plannedOccurrenceID == M3ManualActionLabScenario.restAID)
        #expect(earlyRest.startedAt == start.addingTimeInterval(9 * 60 + 55))
        let earlyExecutionID = earlyRest.executionID
        let intervalCount = session.executionHistory.count

        try session.advanceToNextBoundary()
        let boundaryRest = try #require(session.currentActual)
        #expect(session.now == start.addingTimeInterval(10 * 60))
        #expect(boundaryRest.executionID == earlyExecutionID)
        #expect(boundaryRest.plannedOccurrenceID == M3ManualActionLabScenario.restAID)
        #expect(session.executionHistory.count == intervalCount)

        for totalMinutes in 1...3 {
            try session.extendRest(bySeconds: 5 * 60)
            let extendedRest = try #require(session.currentActual)
            #expect(extendedRest.executionID == earlyExecutionID)
            #expect(extendedRest.endedAt == nil)
            #expect(session.currentExtension?.totalSeconds == totalMinutes * 5 * 60)
        }
        #expect(session.extensionDeadline == start.addingTimeInterval(28 * 60))
        try session.advanceToNextBoundary()
        let focusC = try #require(session.currentActual)
        #expect(session.now == start.addingTimeInterval(28 * 60))
        #expect(focusC.kind == .focus)
        #expect(focusC.plannedOccurrenceID == M3ManualActionLabScenario.focusCID)
        #expect(focusC.executionID != earlyExecutionID)
        #expect(session.executionHistory.first(where: {
            $0.executionID == earlyExecutionID
        })?.endedAt == focusC.startedAt)
        #expect(!session.executionHistory.contains {
            $0.plannedOccurrenceID == M3ManualActionLabScenario.focusBID
                || $0.plannedOccurrenceID == M3ManualActionLabScenario.restBID
        })
    }

    @Test("a proven five-second Rest binding extends through reopen and syncs at 09:28")
    func earlyBoundRestExtensionPersistsAndResynchronizes() throws {
        let fixture = try A11RepositoryFixture()
        defer { fixture.remove() }
        let service = a11Service(repository: fixture.repository)
        let start = M3ManualActionLabScenario.workdayStart
        let restStartsAt = start.addingTimeInterval(9 * 60 + 55)

        let focus = try service.prepare(
            .manualSwitch(
                target: .focus,
                plannedOccurrenceID: M3ManualActionLabScenario.focusAID
            ),
            operationID: a11ID(410),
            at: start,
            executionID: a11ID(411)
        )
        _ = try service.apply(focus)

        #expect(throws: M3RuntimeActionServiceError.invalidOccurrenceBinding) {
            try service.prepare(
                .manualSwitch(
                    target: .rest,
                    plannedOccurrenceID: M3ManualActionLabScenario.restAID
                ),
                operationID: a11ID(412),
                at: restStartsAt.addingTimeInterval(-0.001),
                executionID: a11ID(413)
            )
        }
        let earlyRestAction = try service.prepare(
            .manualSwitch(
                target: .rest,
                plannedOccurrenceID: M3ManualActionLabScenario.restAID
            ),
            operationID: a11ID(414),
            at: restStartsAt,
            executionID: a11ID(415)
        )
        _ = try service.apply(earlyRestAction)
        let earlyExecutionID = try #require(earlyRestAction.executionID)
        let restAEnd = start.addingTimeInterval(13 * 60)
        let extensionTime = start.addingTimeInterval(10 * 60)
        #expect(earlyRestAction.transition.start?.plannedOccurrenceID
            == M3ManualActionLabScenario.restAID)
        #expect(try service.inspect(at: extensionTime).currentExecutionID == earlyExecutionID)
        #expect(try service.inspect(at: extensionTime).currentState == .rest)

        for totalMinutes in 1...3 {
            let command = try service.prepareRestExtension(
                by: 5 * 60,
                operationID: a11ID(UInt64(420 + totalMinutes)),
                at: extensionTime
            )
            _ = try service.applyRestExtension(command)
            let progress = try #require(try service.restExtensionProgress(for: earlyExecutionID))
            #expect(progress.totalSeconds == totalMinutes * 5 * 60)
            #expect(progress.effectiveEndAt
                == restAEnd.addingTimeInterval(Double(totalMinutes * 5 * 60)))
            let current = try #require(fixture.repository.loadSnapshot().actualIntervals.first {
                $0.endedAt == nil
            })
            #expect(current.executionID == earlyExecutionID)
            #expect(current.startedAt == restStartsAt)
            #expect(current.endedAt == nil)
            try fixture.repository.validate()
        }

        try fixture.reopen()
        let reopenedService = a11Service(repository: fixture.repository)
        let reopenedProgress = try #require(
            try reopenedService.restExtensionProgress(for: earlyExecutionID)
        )
        #expect(reopenedProgress.totalSeconds == 15 * 60)
        #expect(reopenedProgress.effectiveEndAt == start.addingTimeInterval(28 * 60))
        #expect(try reopenedService.inspect().currentExecutionID == earlyExecutionID)
        try fixture.repository.validate()

        let synchronization = try reopenedService.prepare(
            .syncTrackedState(
                target: .focus,
                plannedOccurrenceID: M3ManualActionLabScenario.focusCID
            ),
            operationID: a11ID(430),
            at: start.addingTimeInterval(28 * 60),
            executionID: a11ID(431)
        )
        _ = try reopenedService.apply(synchronization)
        let snapshot = try fixture.repository.loadSnapshot()
        let restA = try #require(snapshot.actualIntervals.first {
            $0.executionID == earlyExecutionID
        })
        let focusC = try #require(snapshot.actualIntervals.first {
            $0.executionID == a11ID(431)
        })
        #expect(restA.startedAt == restStartsAt)
        #expect(restA.endedAt == start.addingTimeInterval(28 * 60))
        #expect(focusC.kind == .focus)
        #expect(focusC.plannedOccurrenceID == M3ManualActionLabScenario.focusCID)
        #expect(focusC.startedAt == start.addingTimeInterval(28 * 60))
        #expect(focusC.executionID != earlyExecutionID)
        #expect(!snapshot.actualIntervals.contains {
            $0.plannedOccurrenceID == M3ManualActionLabScenario.focusBID
                || $0.plannedOccurrenceID == M3ManualActionLabScenario.restBID
        })
        try fixture.repository.validate()
    }

    @Test("an early planned Rest without a typed manual-start receipt cannot extend")
    func pseudoBoundEarlyRestCannotExtend() throws {
        let fixture = try A11RepositoryFixture()
        defer { fixture.remove() }
        let base = try fixture.repository.loadSnapshot()
        let runtime = try #require(base.runtime)
        let restOccurrence = try #require(base.plannedOccurrences.first {
            $0.occurrenceID == M3ManualActionLabScenario.restAID
        })
        let earlyStart = restOccurrence.startsAt.addingTimeInterval(-5)
        let coverage = try M3ManualActionLabScenario.admission(base).coverage(for: earlyStart)
        let workday = M3WorkdaySnapshot(
            ruleID: coverage.ruleID,
            ruleRevision: coverage.ruleRevision,
            localDayKey: coverage.localDayKey,
            startsAt: coverage.startAt,
            endsAt: coverage.endAt,
            timeZoneIdentifier: coverage.timeZoneIdentifier
        )
        let fakeExecutionID = a11ID(501)
        let fakeActual = M3ActualInterval(
            executionID: fakeExecutionID,
            kind: .rest,
            startedAt: earlyStart,
            endedAt: nil,
            plannedOccurrenceID: restOccurrence.occurrenceID,
            provenanceKind: .selectedDayPlan,
            reasonCode: "nativeTransition",
            workdaySnapshot: workday
        )
        let fakeSnapshot = M3DataSnapshot(
            plannedOccurrences: base.plannedOccurrences,
            actualIntervals: [fakeActual],
            runtime: M3RuntimeState(
                deviceID: runtime.deviceID,
                configuration: runtime.configuration,
                session: nil,
                onboarding: nil,
                activeExecutionID: fakeExecutionID,
                sessionRevision: runtime.sessionRevision
            ),
            quarantine: base.quarantine,
            planDocuments: base.planDocuments,
            reminderDocuments: base.reminderDocuments,
            actionReceipts: [],
            lifecycleIntervals: base.lifecycleIntervals,
            actionEvents: base.actionEvents,
            deviceIdentities: base.deviceIdentities,
            retentionState: base.retentionState,
            planProposals: base.planProposals
        )
        try fixture.repository.install(fakeSnapshot)
        let service = a11Service(repository: fixture.repository)
        let extensionTime = M3ManualActionLabScenario.workdayStart
            .addingTimeInterval(10 * 60)

        #expect(throws: M3DataRepositoryError.staleRestExtension) {
            try service.prepareRestExtension(
                by: 5 * 60,
                operationID: a11ID(502),
                at: extensionTime
            )
        }
        let forgedCommand = M3RestExtensionCommand(
            operationID: a11ID(502),
            executionID: fakeExecutionID,
            actualStartedAt: earlyStart,
            plannedOccurrenceID: restOccurrence.occurrenceID,
            workday: workday,
            configurationToken: runtime.configuration.base64EncodedString(),
            at: extensionTime,
            addedSeconds: 5 * 60,
            previousOperationID: nil,
            previousTotalSeconds: 0,
            previousEffectiveEndAt: restOccurrence.endsAt,
            baseEndAt: restOccurrence.endsAt,
            totalSeconds: 5 * 60,
            effectiveEndAt: restOccurrence.endsAt.addingTimeInterval(5 * 60)
        )
        #expect(throws: M3DataRepositoryError.staleRestExtension) {
            try fixture.repository.applyRestExtension(command: forgedCommand)
        }
        #expect(try fixture.repository.loadSnapshot() == fakeSnapshot)
    }

    @Test("extension end rejects an expired Focus target and starts the current Rest occurrence")
    func extensionEndRejectsStaleScheduledTarget() throws {
        let fixture = try A11RepositoryFixture()
        defer { fixture.remove() }
        let service = try fixture.installOpenRest()
        let start = M3ManualActionLabScenario.workdayStart
        let deadline = start.addingTimeInterval(18 * 60)
        let staleAction = try service.prepare(
            .syncTrackedState(
                target: .focus,
                plannedOccurrenceID: M3ManualActionLabScenario.focusBID
            ),
            operationID: a11ID(301),
            at: deadline.addingTimeInterval(-1),
            executionID: a11ID(302)
        )
        let staleTransition = M3ActualTransition(
            operationID: staleAction.transition.operationID,
            at: deadline,
            start: staleAction.transition.start,
            runtimeContext: staleAction.transition.runtimeContext
        )
        let extensionCommand = try service.prepareRestExtension(
            by: 5 * 60,
            operationID: a11ID(303),
            at: start.addingTimeInterval(10 * 60)
        )
        _ = try service.applyRestExtension(extensionCommand)

        #expect(throws: M3DataRepositoryError.staleRuntimeAction) {
            try fixture.repository.transitionActual(staleTransition)
        }

        let correctAction = try service.prepare(
            .syncTrackedState(
                target: .rest,
                plannedOccurrenceID: M3ManualActionLabScenario.restBID
            ),
            operationID: a11ID(304),
            at: deadline,
            executionID: a11ID(305)
        )
        _ = try service.apply(correctAction)
        let snapshot = try fixture.repository.loadSnapshot()
        let restA = try #require(snapshot.actualIntervals.first {
            $0.executionID == a11ID(13)
        })
        let restB = try #require(snapshot.actualIntervals.first {
            $0.executionID == a11ID(305)
        })
        #expect(restA.endedAt == deadline)
        #expect(restB.kind == .rest)
        #expect(restB.startedAt == deadline)
        #expect(restB.plannedOccurrenceID == M3ManualActionLabScenario.restBID)
        try fixture.repository.validate()
    }

    @Test("Focus Now interrupts Rest and starts a temporary Focus when no Focus block is active")
    func focusNowInterruptsRest() throws {
        let session = try M3ManualActionsLabSession.openIsolated()
        defer { session.close() }
        let start = M3ManualActionLabScenario.workdayStart

        try session.startFocusNow()
        try session.advanceToNextBoundary()
        let rest = try #require(session.currentActual)
        #expect(rest.kind == .rest)
        #expect(rest.plannedOccurrenceID == M3ManualActionLabScenario.restAID)
        try session.stepClock(seconds: 1)
        #expect(session.canStartFocusNow)

        try session.startFocusNow()
        let focus = try #require(session.currentActual)
        #expect(focus.kind == .focus)
        #expect(focus.plannedOccurrenceID == nil)
        #expect(focus.executionID != rest.executionID)
        #expect(session.executionHistory.first(where: {
            $0.executionID == rest.executionID
        })?.endedAt == start.addingTimeInterval(10 * 60 + 1))
        #expect(session.availableExtensions.isEmpty)
        #expect(session.snapshot.plannedOccurrences.count == 6)
    }

    @Test("Away suppresses an extension prepared for the interrupted Rest")
    func awaySupersedesRestExtension() throws {
        let fixture = try A11RepositoryFixture()
        defer { fixture.remove() }
        let service = try fixture.installOpenRest()
        let at = M3ManualActionLabScenario.workdayStart.addingTimeInterval(10 * 60 + 1)
        let away = try service.prepare(
            .recordLifecycle(target: .away),
            operationID: a11ID(200),
            at: at,
            executionID: a11ID(201)
        )
        _ = try service.apply(away)

        #expect(try service.inspect().currentState == .away)
        #expect(service.availableRestExtensionSeconds(at: at).isEmpty)
        #expect(throws: M3DataRepositoryError.staleRestExtension) {
            try service.prepareRestExtension(
                by: 60,
                operationID: a11ID(202),
                at: at.addingTimeInterval(1)
            )
        }
        #expect(try fixture.repository.loadSnapshot().actionEvents.filter {
            $0.kind == M3RestExtensionCommand.eventKind
        }.isEmpty)
    }
}

@MainActor
private final class A11RepositoryFixture {
    let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a11-tests-\(UUID().uuidString)")
    let storeURL: URL
    private(set) var repository: CoreDataM3DataRepository

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        storeURL = root.appending(path: "a11.sqlite")
        repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
        try repository.install(
            M3ManualActionLabScenario.makeSnapshot(identity: a11ID(1))
        )
    }

    func installOpenRest() throws -> M3RuntimeActionService {
        let service = a11Service(repository: repository)
        let start = M3ManualActionLabScenario.workdayStart
        let focus = try service.prepare(
            .manualSwitch(
                target: .focus,
                plannedOccurrenceID: M3ManualActionLabScenario.focusAID
            ),
            operationID: a11ID(10),
            at: start,
            executionID: a11ID(11)
        )
        _ = try service.apply(focus)
        let rest = try service.prepare(
            .syncTrackedState(
                target: .rest,
                plannedOccurrenceID: M3ManualActionLabScenario.restAID
            ),
            operationID: a11ID(12),
            at: start.addingTimeInterval(10 * 60),
            executionID: a11ID(13)
        )
        _ = try service.apply(rest)
        return service
    }

    func reopen() throws {
        try repository.shutdown()
        repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
    }

    func remove() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
}

private func a11Service(
    repository: any M3DataRepository
) -> M3RuntimeActionService {
    M3RuntimeActionService(
        repository: repository,
        admission: M3ManualActionLabScenario.admission
    )
}

private func a11ID(_ value: UInt64) -> UUID {
    UUID(uuidString: String(format: "A1100000-0000-0000-0000-%012llX", value))!
}
#endif
