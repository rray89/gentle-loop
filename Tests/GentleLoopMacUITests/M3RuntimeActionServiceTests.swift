#if DEBUG
import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M3-A03 native runtime actions") @MainActor
struct M3RuntimeActionServiceTests {
    @Test("fresh native Lab data persists Focus -> Rest -> Idle and reopens")
    func nativeWorkflowPersistsAndReopens() throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        let identity = id(100)
        try fixture.repository.install(
            try M3RuntimeActionService.makeFreshLabSnapshot(identity: identity)
        )
        let service = makeRuntimeService(repository: fixture.repository)
        let start = TemporalLabFoundationSample.start
        let focusOccurrence = try #require(
            fixture.repository.loadSnapshot().plannedOccurrences.first { $0.kind == .focus }
        )
        let restOccurrence = try #require(
            fixture.repository.loadSnapshot().plannedOccurrences.first { $0.kind == .rest }
        )

        let focus = try service.prepare(
            .manualSwitch(
                target: .focus,
                plannedOccurrenceID: focusOccurrence.occurrenceID
            ),
            operationID: id(101), at: start, executionID: id(102)
        )
        _ = try service.apply(focus)
        let rest = try service.prepare(
            .manualSwitch(
                target: .rest,
                plannedOccurrenceID: restOccurrence.occurrenceID
            ),
            operationID: id(103), at: restOccurrence.startsAt,
            executionID: id(104)
        )
        _ = try service.apply(rest)
        let idle = try service.prepare(
            .syncTrackedState(target: .idle, plannedOccurrenceID: nil),
            operationID: id(105), at: restOccurrence.startsAt.addingTimeInterval(60),
            executionID: id(106)
        )
        _ = try service.apply(idle)

        let snapshot = try fixture.repository.loadSnapshot()
        #expect(snapshot.runtime?.session == nil)
        #expect(snapshot.actualIntervals.map(\.kind) == [.focus, .rest, .idle])
        #expect(snapshot.actualIntervals[0].plannedOccurrenceID == focusOccurrence.occurrenceID)
        #expect(snapshot.actualIntervals[1].plannedOccurrenceID == restOccurrence.occurrenceID)
        #expect(snapshot.actualIntervals[2].plannedOccurrenceID == nil)
        #expect(snapshot.actualIntervals.allSatisfy { $0.endedAt != nil } == false)
        #expect(snapshot.actualIntervals.filter { $0.endedAt == nil }.count == 1)
        let inspector = try service.inspect()
        #expect(inspector.currentState == .idle)
        #expect(inspector.currentOccurrenceID == nil)
        #expect(inspector.currentExecutionID == id(106))
        #expect(inspector.lastAction?.id == id(105))
        #expect(inspector.lastAction?.executionID == id(106))

        try fixture.repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        defer { try? reopened.shutdown() }
        let reopenedInspector = try makeRuntimeService(repository: reopened).inspect()
        #expect(reopenedInspector.currentState == .idle)
        #expect(reopenedInspector.currentExecutionID == id(106))
        #expect(reopenedInspector.lastAction?.id == id(105))
    }

    @Test("one immutable action replays durably and a changed payload is rejected")
    func replayUsesSameRequest() throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        try installFresh(on: fixture)
        let service = makeRuntimeService(repository: fixture.repository)
        let action = try service.prepare(
            .manualSwitch(target: .focus, plannedOccurrenceID: nil),
            operationID: id(110), at: TemporalLabFoundationSample.start,
            executionID: id(111)
        )

        let first = try service.apply(action)
        let replay = try service.apply(action)
        #expect(replay == first)
        #expect(try fixture.repository.loadSnapshot().actualIntervals.count == 1)

        let changedRequest = M3RuntimeAction(
            request: .syncTrackedState(target: .focus, plannedOccurrenceID: nil),
            transition: action.transition
        )
        #expect(throws: M3RuntimeActionServiceError.invalidAction) {
            try service.apply(changedRequest)
        }
        let missingRequest = M3RuntimeAction(transition: action.transition)
        #expect(throws: M3RuntimeActionServiceError.invalidAction) {
            try service.apply(missingRequest)
        }

        let changed = M3RuntimeAction(
            request: .manualSwitch(target: .focus, plannedOccurrenceID: nil),
            transition: M3ActualTransition(
                operationID: action.id,
                at: action.transition.at,
                start: M3ActualStart(
                    executionID: id(112), kind: .focus,
                    plannedOccurrenceID: nil
                )
            )
        )
        #expect(throws: M3DataRepositoryError.duplicateOperationID) {
            try service.apply(changed)
        }
        #expect(try fixture.repository.loadSnapshot().actualIntervals.count == 1)
    }

    @Test("repository represents every six-state replacement")
    func sixStatePairMatrixKeepsOneOpenInterval() throws {
        let kinds: [M3ActualKind] = [
            .focus, .rest, .idle, .away, .unavailable, .unknown,
        ]
        for (sourceIndex, source) in kinds.enumerated() {
            for (targetIndex, target) in kinds.enumerated() {
                let fixture = try RuntimeFixture()
                try installFresh(on: fixture)
                let start = TemporalLabFoundationSample.start
                let sourceID = id(300 + sourceIndex * 6 + targetIndex)
                try fixture.repository.install(
                    snapshotWithOpenActual(
                        try M3RuntimeActionService.makeFreshLabSnapshot(identity: id(999)),
                        kind: source,
                        executionID: sourceID,
                        startedAt: start
                    )
                )
                _ = try fixture.repository.transitionActual(M3ActualTransition(
                    operationID: id(400 + sourceIndex * 6 + targetIndex),
                    at: start.addingTimeInterval(60),
                    start: M3ActualStart(
                        executionID: id(500 + sourceIndex * 6 + targetIndex),
                        kind: target,
                        plannedOccurrenceID: nil
                    )
                ))
                let snapshot = try fixture.repository.loadSnapshot()
                #expect(snapshot.actualIntervals.filter { $0.endedAt == nil }.count == 1)
                #expect(snapshot.actualIntervals.last?.kind == target)
                fixture.remove()
            }
        }
    }

    @Test("same-time competitors serialize and a failed write leaves the inspector unchanged")
    func concurrencyAndFailure() async throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        try installFresh(on: fixture)
        let service = makeRuntimeService(repository: fixture.repository)
        let start = TemporalLabFoundationSample.start
        _ = try service.apply(try service.prepare(
            .manualSwitch(target: .focus, plannedOccurrenceID: nil),
            operationID: id(600), at: start, executionID: id(601)
        ))
        let rest = try service.prepare(
            .manualSwitch(target: .rest, plannedOccurrenceID: nil),
            operationID: id(602), at: start.addingTimeInterval(60),
            executionID: id(603)
        )
        let idle = try service.prepare(
            .syncTrackedState(target: .idle, plannedOccurrenceID: nil),
            operationID: id(604), at: start.addingTimeInterval(60),
            executionID: id(605)
        )
        async let first: Result<M3ActualTransitionResult, Error> = Result {
            try service.apply(rest)
        }
        async let second: Result<M3ActualTransitionResult, Error> = Result {
            try service.apply(idle)
        }
        let outcomes = await [first, second]
        #expect(outcomes.filter { if case .success = $0 { true } else { false } }.count == 1)
        #expect(try fixture.repository.loadSnapshot().actualIntervals.filter { $0.endedAt == nil }.count == 1)

        let before = try service.inspect()
        let failing = FailingRuntimeRepository(snapshot: try fixture.repository.loadSnapshot())
        let failingService = makeRuntimeService(repository: failing)
        let action = try failingService.prepare(
            .recordLifecycle(target: .away),
            operationID: id(606), at: start.addingTimeInterval(120),
            executionID: id(607)
        )
        #expect(throws: M3DataRepositoryError.storeUnavailable) {
            try failingService.apply(action)
        }
        #expect(try failingService.inspect() == before)
    }

    @Test("invalid time is rejected without changing the native state")
    func invalidTimeRollsBack() throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        try installFresh(on: fixture)
        let service = makeRuntimeService(repository: fixture.repository)
        let start = TemporalLabFoundationSample.start
        _ = try service.apply(try service.prepare(
            .manualSwitch(target: .focus, plannedOccurrenceID: nil),
            operationID: id(700), at: start, executionID: id(701)
        ))
        let invalid = try service.prepare(
            .manualSwitch(target: .rest, plannedOccurrenceID: nil),
            operationID: id(702), at: start, executionID: id(703)
        )
        #expect(throws: M3DataRepositoryError.invalidActualInterval) {
            try service.apply(invalid)
        }
        let inspector = try service.inspect()
        #expect(inspector.currentState == .focus)
        #expect(inspector.currentExecutionID == id(701))
        #expect(inspector.lastAction?.id == id(700))
    }

    @Test("declared coverage rejects before-start, end, and after-end actions")
    func coverageBoundariesRejectWithoutMutation() throws {
        let start = TemporalLabFoundationSample.start
        let dates = [start.addingTimeInterval(-1), start.addingTimeInterval(8 * 60 * 60)]
        for (offset, date) in dates.enumerated() {
            let fixture = try RuntimeFixture()
            try installFresh(on: fixture)
            let service = makeRuntimeService(repository: fixture.repository)
            #expect(throws: M3RuntimeActionServiceError.outsideTrackingCoverage) {
                try service.prepare(
                    .manualSwitch(target: .focus, plannedOccurrenceID: nil),
                    operationID: id(720 + offset), at: date,
                    executionID: id(730 + offset)
                )
            }
            let before = try fixture.repository.loadSnapshot()
            let bypass = M3RuntimeAction(
                request: .manualSwitch(target: .focus, plannedOccurrenceID: a03FocusOccurrenceID),
                transition: M3ActualTransition(
                    operationID: id(740 + offset),
                    at: date,
                    start: M3ActualStart(
                        executionID: id(750 + offset),
                        kind: .focus,
                        plannedOccurrenceID: a03FocusOccurrenceID
                    )
                )
            )
            #expect(throws: M3RuntimeActionServiceError.outsideTrackingCoverage) {
                try service.apply(bypass)
            }
            #expect(try fixture.repository.loadSnapshot() == before)
            fixture.remove()
        }

        let afterEndFixture = try RuntimeFixture()
        defer { afterEndFixture.remove() }
        try installFresh(on: afterEndFixture)
        let afterEndService = makeRuntimeService(repository: afterEndFixture.repository)
        #expect(throws: M3RuntimeActionServiceError.outsideTrackingCoverage) {
            try afterEndService.prepare(
                .manualSwitch(target: .focus, plannedOccurrenceID: nil),
                operationID: id(725), at: start.addingTimeInterval(8 * 60 * 60 + 1),
                executionID: id(735)
            )
        }

        let uninitializedFixture = try RuntimeFixture()
        defer { uninitializedFixture.remove() }
        try installFresh(on: uninitializedFixture)
        let uninitializedService = makeRuntimeService(repository: uninitializedFixture.repository)
        #expect(try uninitializedService.inspect(at: start).projection == .uninitialized)
        #expect(throws: M3RuntimeActionServiceError.invalidProjection) {
            try uninitializedService.inspect(at: start.addingTimeInterval(1))
        }
    }

    @Test("exact coverage start accepts one command and replays its same receipt")
    func exactCoverageStartAndReplay() throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        try installFresh(on: fixture)
        let service = makeRuntimeService(repository: fixture.repository)
        let action = try service.prepare(
            .manualSwitch(
                target: .focus,
                plannedOccurrenceID: a03FocusOccurrenceID
            ),
            operationID: id(760), at: TemporalLabFoundationSample.start,
            executionID: id(761)
        )
        let first = try service.apply(action)
        #expect(try service.apply(action) == first)
        let snapshot = try fixture.repository.loadSnapshot()
        #expect(snapshot.actualIntervals.count == 1)
        #expect(snapshot.actionReceipts.count == 1)
        #expect(snapshot.actualIntervals.first?.startedAt == TemporalLabFoundationSample.start)
    }

    @Test("unrelated native fixtures are refused by the persisted scenario contract")
    func unsupportedFixtureIsRefused() throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        let before = try TemporalLabFoundationSample.make(identity: id(770))
        try fixture.repository.install(before)
        let service = makeRuntimeService(repository: fixture.repository)
        #expect(!service.canRun(snapshot: before))
        #expect(throws: M3RuntimeActionServiceError.unsupportedScenario) {
            try service.prepare(
                .manualSwitch(target: .focus, plannedOccurrenceID: nil),
                operationID: id(771), at: TemporalLabFoundationSample.start,
                executionID: id(772)
            )
        }
        #expect(try fixture.repository.loadSnapshot() == before)
    }

    @Test("Temporal Lab session exposes the native workflow and clear stays isolated")
    func sessionWorkflowAndIsolation() throws {
        let fixture = try RuntimeSessionFixture()
        defer { fixture.remove() }
        let session = try fixture.session()
        try session.loadRuntimeExecutionSample()
        #expect(session.snapshot.runtime?.session == nil)
        #expect(session.snapshot.actualIntervals.isEmpty)

        let start = TemporalLabFoundationSample.start
        let focusOccurrence = try #require(session.snapshot.plannedOccurrences.first {
            $0.kind == .focus
        })
        let restOccurrence = try #require(session.snapshot.plannedOccurrences.first {
            $0.kind == .rest
        })
        let focusBinding = session.manualPlannedOccurrenceID(for: .focus)
        #expect(focusBinding == focusOccurrence.occurrenceID)
        _ = try session.applyRuntimeAction(try session.prepareRuntimeAction(
            target: .focus,
            plannedOccurrenceID: focusBinding
        ))
        session.clock.step(seconds: 60)
        let earlyRestBinding = session.manualPlannedOccurrenceID(for: .rest)
        #expect(earlyRestBinding == nil)
        _ = try session.applyRuntimeAction(try session.prepareRuntimeAction(
            target: .rest,
            plannedOccurrenceID: earlyRestBinding
        ))
        let temporaryRest = try #require(session.snapshot.actualIntervals.last)
        #expect(temporaryRest.kind == .rest)
        #expect(temporaryRest.plannedOccurrenceID == nil)
        session.clock.step(seconds: 60)
        _ = try session.applyRuntimeAction(try session.prepareRuntimeAction(target: .idle))
        #expect(session.runtimeInspector?.currentState == .idle)
        let fiveSecondsBeforeRest = restOccurrence.startsAt.addingTimeInterval(-5)
        session.clock.step(seconds: fiveSecondsBeforeRest.timeIntervalSince(
            session.clock.read().wallTime
        ))
        let restBinding = session.manualPlannedOccurrenceID(for: .rest)
        #expect(restBinding == restOccurrence.occurrenceID)
        let scheduledRest = try session.prepareRuntimeAction(
            target: .rest,
            plannedOccurrenceID: restBinding
        )
        #expect(scheduledRest.transition.start?.plannedOccurrenceID == restOccurrence.occurrenceID)
        _ = try session.applyRuntimeAction(scheduledRest)
        #expect(session.runtimeInspector?.currentState == .rest)
        #expect(session.runtimeInspector?.lastAction?.targetKind == .rest)
        #expect(session.snapshot.actualIntervals.count == 4)
        #expect(session.snapshot.actualIntervals.last?.plannedOccurrenceID == restOccurrence.occurrenceID)
        #expect(session.snapshot.actualIntervals[0].startedAt == start)

        try session.clearLabData()
        let reopened = try fixture.session()
        #expect(reopened.snapshot.actualIntervals.isEmpty)
        #expect(reopened.runtimeInspector?.currentState == nil)
    }

    @Test("contract scenario proves manual unbound Focus and tracking end")
    func manualUnboundProjectionAndTrackingEnd() throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        try fixture.repository.install(
            try M3RuntimeActionService.makeContractLabSnapshot(identity: id(800))
        )
        let service = makeRuntimeService(repository: fixture.repository)
        let start = TemporalLabFoundationSample.start
        let end = start.addingTimeInterval(8 * 60 * 60)

        #expect(try service.inspect(at: start.addingTimeInterval(1)).projection == .tracked(.idle))
        let temporary = try service.prepare(
            .manualSwitch(target: .focus, plannedOccurrenceID: nil),
            operationID: id(801), at: start.addingTimeInterval(1), executionID: id(802)
        )
        _ = try service.apply(temporary)
        let focused = try fixture.repository.loadSnapshot().actualIntervals.last
        #expect(focused?.kind == .focus)
        #expect(focused?.plannedOccurrenceID == nil)
        #expect(focused?.provenanceKind == .manual)
        #expect(try service.inspect(at: start.addingTimeInterval(1)).projection == .tracked(.focus))

        let endTemporary = try service.prepare(
            .endTemporary,
            operationID: id(804), at: start.addingTimeInterval(2), executionID: id(805)
        )
        _ = try service.apply(endTemporary)
        #expect(try service.inspect(at: start.addingTimeInterval(2)).projection == .tracked(.idle))

        let endAction = try service.prepare(
            .leaveTracking,
            operationID: id(806), at: end
        )
        _ = try service.apply(endAction)
        let inspector = try service.inspect(at: end)
        #expect(inspector.projection == .notTracked)
        #expect(inspector.currentState == nil)
        #expect(try fixture.repository.loadSnapshot().runtime?.activeExecutionID == nil)
    }

    @Test("typed legality rejects same-state and lifecycle bypasses")
    func typedLegalityBoundaries() throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        try fixture.repository.install(
            try M3RuntimeActionService.makeContractLabSnapshot(identity: id(810))
        )
        let service = makeRuntimeService(repository: fixture.repository)
        let start = TemporalLabFoundationSample.start

        #expect(throws: M3RuntimeActionServiceError.invalidAction) {
            try service.prepare(
                .syncTrackedState(target: .idle, plannedOccurrenceID: nil),
                operationID: id(811), at: start.addingTimeInterval(1), executionID: id(812)
            )
        }
        let temporary = try service.prepare(
            .manualSwitch(target: .focus, plannedOccurrenceID: nil),
            operationID: id(813), at: start.addingTimeInterval(1), executionID: id(814)
        )
        _ = try service.apply(temporary)
        #expect(throws: M3RuntimeActionServiceError.invalidOccurrenceBinding) {
            try service.prepare(
                .manualSwitch(
                    target: .focus,
                    plannedOccurrenceID: a03RestOccurrenceID
                ),
                operationID: id(817), at: start.addingTimeInterval(2), executionID: id(818)
            )
        }
        #expect(throws: M3RuntimeActionServiceError.invalidAction) {
            try service.prepare(
                .manualSwitch(target: .focus, plannedOccurrenceID: nil),
                operationID: id(819), at: start.addingTimeInterval(3), executionID: id(820)
            )
        }
        _ = try service.apply(try service.prepare(
            .recordLifecycle(target: .away),
            operationID: id(821), at: start.addingTimeInterval(4), executionID: id(822)
        ))
        #expect(throws: M3RuntimeActionServiceError.invalidAction) {
            try service.prepare(
                .manualSwitch(target: .rest, plannedOccurrenceID: nil),
                operationID: id(823), at: start.addingTimeInterval(5), executionID: id(824)
            )
        }
        _ = try service.apply(try service.prepare(
            .recoverTrackedState(
                target: .focus,
                plannedOccurrenceID: a03FocusOccurrenceID
            ),
            operationID: id(825), at: start.addingTimeInterval(6), executionID: id(826)
        ))
        #expect(try service.inspect().currentState == .focus)
    }

    @Test("lifecycle recording cannot replace one lifecycle state with another")
    func lifecycleOriginMustBeTrackedState() throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        try fixture.repository.install(
            try M3RuntimeActionService.makeContractLabSnapshot(identity: id(827))
        )
        let service = makeRuntimeService(repository: fixture.repository)
        let start = TemporalLabFoundationSample.start
        _ = try service.apply(try service.prepare(
            .recordLifecycle(target: .away),
            operationID: id(828), at: start.addingTimeInterval(1), executionID: id(829)
        ))

        #expect(throws: M3RuntimeActionServiceError.invalidAction) {
            try service.prepare(
                .recordLifecycle(target: .unavailable),
                operationID: id(830), at: start.addingTimeInterval(2), executionID: id(831)
            )
        }
    }

    @Test("projection rejects open and closed Actual history beyond tracking end")
    func projectionRejectsTrackingEndOverrun() throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        let base = try M3RuntimeActionService.makeContractLabSnapshot(identity: id(832))
        let service = makeRuntimeService(repository: fixture.repository)
        let start = TemporalLabFoundationSample.start
        let end = start.addingTimeInterval(8 * 60 * 60)
        let initial = try #require(base.actualIntervals.first)

        try fixture.repository.install(base)
        #expect(throws: M3RuntimeActionServiceError.invalidProjection) {
            try service.inspect(at: end)
        }
        #expect(throws: M3RuntimeActionServiceError.invalidProjection) {
            try service.inspect(at: end.addingTimeInterval(1))
        }

        let closedOverrun = M3ActualInterval(
            executionID: initial.executionID,
            kind: initial.kind,
            startedAt: initial.startedAt,
            endedAt: end.addingTimeInterval(1),
            plannedOccurrenceID: initial.plannedOccurrenceID,
            reasonCode: initial.reasonCode
        )
        try fixture.repository.install(snapshotWithActualIntervals(
            base,
            actualIntervals: [closedOverrun],
            activeExecutionID: nil
        ))
        #expect(throws: M3RuntimeActionServiceError.invalidProjection) {
            try service.inspect(at: end)
        }
        #expect(throws: M3RuntimeActionServiceError.invalidProjection) {
            try service.inspect(at: end.addingTimeInterval(1))
        }
    }

    @Test("typed producer intent is part of the durable operation identity")
    func typedIntentCannotAliasReceipt() throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        try fixture.repository.install(
            try M3RuntimeActionService.makeContractLabSnapshot(identity: id(834))
        )
        let service = makeRuntimeService(repository: fixture.repository)
        let start = TemporalLabFoundationSample.start.addingTimeInterval(1)
        let focusOccurrenceID = try #require(
            fixture.repository.loadSnapshot().plannedOccurrences.first {
                $0.kind == .focus
            }?.occurrenceID
        )
        let manual = try service.prepare(
            .manualSwitch(target: .focus, plannedOccurrenceID: focusOccurrenceID),
            operationID: id(835), at: start, executionID: id(836)
        )
        let scheduled = try service.prepare(
            .syncTrackedState(target: .focus, plannedOccurrenceID: focusOccurrenceID),
            operationID: id(835), at: start, executionID: id(836)
        )
        #expect(manual.transition.start == scheduled.transition.start)
        #expect(manual.transition.runtimeContext != scheduled.transition.runtimeContext)
        _ = try service.apply(manual)
        #expect(throws: M3DataRepositoryError.duplicateOperationID) {
            try service.apply(scheduled)
        }
        #expect(try fixture.repository.loadSnapshot().actionReceipts.count == 1)
    }

    @Test("a prepared no-open action is stale after initialization")
    func noOpenPredecessorCannotBeReinterpreted() throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        try installFresh(on: fixture)
        let service = makeRuntimeService(repository: fixture.repository)
        let start = TemporalLabFoundationSample.start
        let first = try service.prepare(
            .manualSwitch(target: .focus, plannedOccurrenceID: nil),
            operationID: id(837), at: start, executionID: id(838)
        )
        let preparedSecond = try service.prepare(
            .manualSwitch(target: .rest, plannedOccurrenceID: nil),
            operationID: id(839), at: start, executionID: id(840)
        )
        let second = M3RuntimeAction(
            request: preparedSecond.request!,
            transition: M3ActualTransition(
                operationID: preparedSecond.id,
                at: start.addingTimeInterval(1),
                start: preparedSecond.transition.start,
                runtimeContext: preparedSecond.transition.runtimeContext
            )
        )
        _ = try service.apply(first)
        #expect(throws: M3DataRepositoryError.staleRuntimeAction) {
            try service.apply(second)
        }
        let snapshot = try fixture.repository.loadSnapshot()
        #expect(snapshot.actualIntervals.filter { $0.endedAt == nil }.map(\.kind) == [.focus])
        #expect(snapshot.actionReceipts.map(\.operationID) == [first.id])
    }

    @Test("atomic predecessor guard rejects the deterministic interleaving")
    func forwardingInterleavingRejectsStaleManualAction() throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        try fixture.repository.install(
            try M3RuntimeActionService.makeContractLabSnapshot(identity: id(841))
        )
        let peer = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        defer { try? peer.shutdown() }
        let peerService = makeRuntimeService(repository: peer)
        let forwarding = ForwardingRuntimeRepository(base: fixture.repository)
        let service = makeRuntimeService(repository: forwarding)
        let start = TemporalLabFoundationSample.start
        let away = try peerService.prepare(
            .recordLifecycle(target: .away),
            operationID: id(842), at: start.addingTimeInterval(1), executionID: id(843)
        )
        let manual = try service.prepare(
            .manualSwitch(target: .focus, plannedOccurrenceID: nil),
            operationID: id(844), at: start.addingTimeInterval(2), executionID: id(845)
        )
        forwarding.beforeDelegate = { _ = try peerService.apply(away) }

        #expect(throws: M3DataRepositoryError.staleRuntimeAction) {
            try service.apply(manual)
        }
        let snapshot = try fixture.repository.loadSnapshot()
        #expect(snapshot.actualIntervals.filter { $0.endedAt == nil }.map(\.kind) == [.away])
        #expect(snapshot.actionReceipts.map(\.operationID) == [away.id])
    }

    @Test("bound occurrence and configuration tokens reject stale mutations")
    func mutableAdmissionInputsAreGuarded() throws {
        let occurrenceFixture = try RuntimeFixture()
        defer { occurrenceFixture.remove() }
        try occurrenceFixture.repository.install(
            try M3RuntimeActionService.makeContractLabSnapshot(identity: id(846))
        )
        let occurrenceForwarding = ForwardingRuntimeRepository(base: occurrenceFixture.repository)
        let occurrenceService = makeRuntimeService(repository: occurrenceForwarding)
        let start = TemporalLabFoundationSample.start
        let focusID = try #require(
            occurrenceFixture.repository.loadSnapshot().plannedOccurrences.first {
                $0.kind == .focus
            }?.occurrenceID
        )
        let bound = try occurrenceService.prepare(
            .manualSwitch(target: .focus, plannedOccurrenceID: focusID),
            operationID: id(847), at: start.addingTimeInterval(1), executionID: id(848)
        )
        occurrenceForwarding.beforeDelegate = {
            let current = try occurrenceFixture.repository.loadSnapshot()
            try occurrenceFixture.repository.install(
                try snapshotChangingPlannedOccurrence(current, occurrenceID: focusID)
            )
        }
        #expect(throws: M3DataRepositoryError.staleRuntimeAction) {
            try occurrenceService.apply(bound)
        }
        #expect(try occurrenceFixture.repository.loadSnapshot().actionReceipts.isEmpty)

        let configurationFixture = try RuntimeFixture()
        defer { configurationFixture.remove() }
        try configurationFixture.repository.install(
            try M3RuntimeActionService.makeContractLabSnapshot(identity: id(849))
        )
        let configurationForwarding = ForwardingRuntimeRepository(base: configurationFixture.repository)
        let configurationService = makeRuntimeService(repository: configurationForwarding)
        let configurationAction = try configurationService.prepare(
            .manualSwitch(target: .focus, plannedOccurrenceID: nil),
            operationID: id(850), at: start.addingTimeInterval(1), executionID: id(851)
        )
        configurationForwarding.beforeDelegate = {
            let current = try configurationFixture.repository.loadSnapshot()
            try configurationFixture.repository.install(
                try snapshotChangingConfiguration(current)
            )
        }
        #expect(throws: M3DataRepositoryError.staleRuntimeAction) {
            try configurationService.apply(configurationAction)
        }
        #expect(try configurationFixture.repository.loadSnapshot().actionReceipts.isEmpty)
    }

    @Test("unrelated store changes do not stale a runtime action")
    func unrelatedStoreChangeDoesNotStale() throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        try fixture.repository.install(
            try M3RuntimeActionService.makeContractLabSnapshot(identity: id(852))
        )
        let forwarding = ForwardingRuntimeRepository(base: fixture.repository)
        let service = makeRuntimeService(repository: forwarding)
        let start = TemporalLabFoundationSample.start
        let action = try service.prepare(
            .manualSwitch(target: .focus, plannedOccurrenceID: nil),
            operationID: id(853), at: start.addingTimeInterval(1), executionID: id(854)
        )
        forwarding.beforeDelegate = {
            let current = try fixture.repository.loadSnapshot()
            try fixture.repository.install(snapshotAddingUnrelatedEvent(current))
        }
        _ = try service.apply(action)
        let snapshot = try fixture.repository.loadSnapshot()
        #expect(snapshot.actionEvents.count == 1)
        #expect(snapshot.actionReceipts.map(\.operationID) == [action.id])
    }

    @Test("legacy nil-context receipts keep their original replay bytes")
    func legacyReceiptBytesRemainReplayable() throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        try installFresh(on: fixture)
        let transition = M3ActualTransition(
            operationID: id(855),
            at: TemporalLabFoundationSample.start,
            start: M3ActualStart(
                executionID: id(856), kind: .focus, plannedOccurrenceID: nil
            )
        )
        let first = try fixture.repository.transitionActual(transition)
        #expect(transition.runtimeContext == nil)
        #expect(try fixture.repository.transitionActual(transition) == first)

        let legacyFixture = try RuntimeFixture()
        defer { legacyFixture.remove() }
        let legacySnapshot = try M3RuntimeActionService.makeFreshLabSnapshot(identity: id(861))
        let legacyData = try JSONEncoder.sortedKeys.encode(LegacyTransitionWire(
            operationID: transition.operationID,
            at: transition.at,
            start: transition.start
        ))
        let legacyResult = M3ActualTransitionResult(
            endedExecutionID: nil,
            activeExecutionID: transition.start?.executionID
        )
        try legacyFixture.repository.install(snapshotWithReceipt(
            legacySnapshot,
            receipt: M3ActionReceipt(
                operationID: transition.operationID,
                requestData: legacyData,
                resultData: try JSONEncoder.sortedKeys.encode(legacyResult)
            )
        ))
        #expect(try legacyFixture.repository.transitionActual(transition) == legacyResult)

        let closeLegacyFixture = try RuntimeFixture()
        defer { closeLegacyFixture.remove() }
        let closeSnapshot = try M3RuntimeActionService.makeContractLabSnapshot(identity: id(863))
        let closeExecutionID = try #require(closeSnapshot.actualIntervals.first?.executionID)
        let closeTransition = M3ActualTransition(
            operationID: id(862),
            at: TemporalLabFoundationSample.start.addingTimeInterval(1),
            start: nil
        )
        let closeLegacyResult = M3ActualTransitionResult(
            endedExecutionID: closeExecutionID,
            activeExecutionID: nil
        )
        let closeLegacyData = try JSONEncoder.sortedKeys.encode(LegacyTransitionWire(
            operationID: closeTransition.operationID,
            at: closeTransition.at,
            start: nil
        ))
        try closeLegacyFixture.repository.install(snapshotWithReceipt(
            closeSnapshot,
            receipt: M3ActionReceipt(
                operationID: closeTransition.operationID,
                requestData: closeLegacyData,
                resultData: try JSONEncoder.sortedKeys.encode(closeLegacyResult)
            )
        ))
        #expect(try closeLegacyFixture.repository.transitionActual(closeTransition) == closeLegacyResult)
    }

    @Test("unknown runtime context versions are rejected")
    func malformedRuntimeContextRejected() throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        try installFresh(on: fixture)
        let start = TemporalLabFoundationSample.start
        let invalidContext = try serviceContextForMalformedVersion(
            fixture.repository.loadSnapshot()
        )
        let action = M3RuntimeAction(
            request: .manualSwitch(target: .focus, plannedOccurrenceID: nil),
            transition: M3ActualTransition(
                operationID: id(857),
                at: start,
                start: M3ActualStart(
                    executionID: id(858), kind: .focus, plannedOccurrenceID: nil
                ),
                runtimeContext: invalidContext
            )
        )
        #expect(throws: M3DataRepositoryError.invalidRuntimeContext) {
            try makeRuntimeService(repository: fixture.repository).apply(action)
        }
        #expect(try fixture.repository.loadSnapshot().actionReceipts.isEmpty)
    }

    @Test("post-commit acknowledgement loss replays the durable receipt")
    func postCommitAcknowledgementLossReplays() throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        try installFresh(on: fixture)
        let wrapper = CommitThenThrowRepository(base: fixture.repository)
        let service = makeRuntimeService(repository: wrapper)
        let action = try service.prepare(
            .manualSwitch(target: .focus, plannedOccurrenceID: nil),
            operationID: id(830), at: TemporalLabFoundationSample.start, executionID: id(831)
        )

        #expect(throws: M3DataRepositoryError.storeUnavailable) {
            try service.apply(action)
        }
        _ = try fixture.repository.transitionActual(M3ActualTransition(
            operationID: id(832),
            at: TemporalLabFoundationSample.start.addingTimeInterval(60),
            start: M3ActualStart(
                executionID: id(833), kind: .rest, plannedOccurrenceID: nil
            )
        ))
        try fixture.repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        defer { try? reopened.shutdown() }
        let reopenedService = makeRuntimeService(repository: reopened)
        #expect(try reopenedService.apply(action) == M3ActualTransitionResult(
            endedExecutionID: nil, activeExecutionID: id(831)
        ))
        #expect(try reopened.loadSnapshot().actualIntervals.count == 2)
        #expect(try reopened.loadSnapshot().actionReceipts.count == 2)
    }

    @Test("two repository handles serialize same and competing actions")
    func twoHandleSerialization() async throws {
        let fixture = try RuntimeFixture()
        defer { fixture.remove() }
        try installFresh(on: fixture)
        let second = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        defer { try? second.shutdown() }
        let firstService = makeRuntimeService(repository: fixture.repository)
        let secondService = makeRuntimeService(repository: second)
        let start = TemporalLabFoundationSample.start
        let same = try firstService.prepare(
            .manualSwitch(target: .focus, plannedOccurrenceID: nil),
            operationID: id(840), at: start, executionID: id(841)
        )
        async let firstReplay: Result<M3ActualTransitionResult, Error> = Result {
            try firstService.apply(same)
        }
        async let secondReplay: Result<M3ActualTransitionResult, Error> = Result {
            try secondService.apply(same)
        }
        let replayOutcomes = await [firstReplay, secondReplay]
        #expect(replayOutcomes.allSatisfy { if case .success = $0 { true } else { false } })
        #expect(try fixture.repository.loadSnapshot().actionReceipts.count == 1)

        let rest = try firstService.prepare(
            .manualSwitch(target: .rest, plannedOccurrenceID: nil),
            operationID: id(842), at: start.addingTimeInterval(60), executionID: id(843)
        )
        let idle = try secondService.prepare(
            .syncTrackedState(target: .idle, plannedOccurrenceID: nil),
            operationID: id(844), at: start.addingTimeInterval(60), executionID: id(845)
        )
        async let firstCompeting: Result<M3ActualTransitionResult, Error> = Result {
            try firstService.apply(rest)
        }
        async let secondCompeting: Result<M3ActualTransitionResult, Error> = Result {
            try secondService.apply(idle)
        }
        let competingOutcomes = await [firstCompeting, secondCompeting]
        #expect(competingOutcomes.filter {
            if case .success = $0 { true } else { false }
        }.count == 1)
        #expect(competingOutcomes.contains {
            guard case let .failure(error) = $0 else { return false }
            return (error as? M3DataRepositoryError) == .staleRuntimeAction
        })
        let final = try fixture.repository.loadSnapshot()
        #expect(final.actualIntervals.filter {
            $0.endedAt == nil
        }.count == 1)
        let receiptIDs = Set(final.actionReceipts.map(\.operationID))
        #expect(receiptIDs.intersection(Set([rest.id, idle.id])).count == 1)
    }

    private func installFresh(on fixture: RuntimeFixture) throws {
        try fixture.repository.install(
            try M3RuntimeActionService.makeFreshLabSnapshot(identity: id(999))
        )
    }
}

@MainActor
private struct RuntimeFixture {
    let root: URL
    let storeURL: URL
    let repository: CoreDataM3DataRepository

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a03-runtime-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        storeURL = root.appending(path: "runtime.sqlite")
        repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
    }

    func remove() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private struct RuntimeSessionFixture {
    let storage: TemporalLabStorage
    let root: URL

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a03-session-\(UUID().uuidString)")
        storage = try TemporalLabStorage(root: root)
    }

    func session() throws -> TemporalLabSession {
        let source = RuntimeClockSource()
        return try TemporalLabSession(
            storage: storage,
            repository: CoreDataM3DataRepository.open(storeURL: storage.repositoryURL),
            clock: TemporalLabClock(source: source.read)
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private final class RuntimeClockSource {
    private let reading = ClockReading(
        wallTime: Date(timeIntervalSince1970: 1_800_000_000),
        continuousTime: .init(scopeID: UUID(), seconds: 0)
    )

    func read() -> ClockReading { reading }
}

private struct FailingRuntimeRepository: M3DataRepository {
    let snapshot: M3DataSnapshot

    func loadSnapshot() throws -> M3DataSnapshot { snapshot }
    func install(_ snapshot: M3DataSnapshot) throws { throw M3DataRepositoryError.storeUnavailable }
    func transitionActual(_ transition: M3ActualTransition) throws -> M3ActualTransitionResult {
        throw M3DataRepositoryError.storeUnavailable
    }
    func validate() throws {}
}

private final class CommitThenThrowRepository: M3DataRepository, @unchecked Sendable {
    let base: any M3DataRepository
    private var shouldThrow = true

    init(base: any M3DataRepository) {
        self.base = base
    }

    func loadSnapshot() throws -> M3DataSnapshot {
        try base.loadSnapshot()
    }

    func install(_ snapshot: M3DataSnapshot) throws {
        try base.install(snapshot)
    }

    func transitionActual(
        _ transition: M3ActualTransition
    ) throws -> M3ActualTransitionResult {
        let result = try base.transitionActual(transition)
        if shouldThrow {
            shouldThrow = false
            throw M3DataRepositoryError.storeUnavailable
        }
        return result
    }

    func validate() throws {
        try base.validate()
    }
}

private final class ForwardingRuntimeRepository: M3DataRepository, @unchecked Sendable {
    let base: any M3DataRepository
    var beforeDelegate: (() throws -> Void)?

    init(base: any M3DataRepository) {
        self.base = base
    }

    func loadSnapshot() throws -> M3DataSnapshot {
        try base.loadSnapshot()
    }

    func install(_ snapshot: M3DataSnapshot) throws {
        try base.install(snapshot)
    }

    func transitionActual(
        _ transition: M3ActualTransition
    ) throws -> M3ActualTransitionResult {
        if let beforeDelegate {
            self.beforeDelegate = nil
            try beforeDelegate()
        }
        return try base.transitionActual(transition)
    }

    func validate() throws {
        try base.validate()
    }
}

private struct LegacyTransitionWire: Codable {
    let operationID: UUID
    let at: Date
    let start: M3ActualStart?
}

private extension JSONEncoder {
    static var sortedKeys: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

private func makeRuntimeService(
    repository: any M3DataRepository
) -> M3RuntimeActionService {
    M3RuntimeActionService(
        repository: repository,
        admission: M3RuntimeActionService.a03Admission
    )
}

private let a03FocusOccurrenceID =
    UUID(uuidString: "A0300000-0000-0000-0000-000000000001")!
private let a03RestOccurrenceID =
    UUID(uuidString: "A0300000-0000-0000-0000-000000000002")!

private func snapshotWithOpenActual(
    _ snapshot: M3DataSnapshot,
    kind: M3ActualKind,
    executionID: UUID,
    startedAt: Date
) -> M3DataSnapshot {
    M3DataSnapshot(
        plannedOccurrences: snapshot.plannedOccurrences,
        actualIntervals: [M3ActualInterval(
            executionID: executionID,
            kind: kind,
            startedAt: startedAt,
            endedAt: nil,
            plannedOccurrenceID: nil,
            reasonCode: "test.open"
        )],
        runtime: M3RuntimeState(
            deviceID: snapshot.runtime!.deviceID,
            configuration: snapshot.runtime!.configuration,
            session: nil,
            onboarding: nil,
            activeExecutionID: executionID
        ),
        quarantine: snapshot.quarantine,
        planDocuments: snapshot.planDocuments,
        reminderDocuments: snapshot.reminderDocuments,
        actionReceipts: snapshot.actionReceipts,
        lifecycleIntervals: snapshot.lifecycleIntervals,
        actionEvents: snapshot.actionEvents,
        deviceIdentities: snapshot.deviceIdentities,
        retentionState: snapshot.retentionState,
        planProposals: snapshot.planProposals
    )
}

private func snapshotWithActualIntervals(
    _ snapshot: M3DataSnapshot,
    actualIntervals: [M3ActualInterval],
    activeExecutionID: UUID?
) -> M3DataSnapshot {
    M3DataSnapshot(
        plannedOccurrences: snapshot.plannedOccurrences,
        actualIntervals: actualIntervals,
        runtime: M3RuntimeState(
            deviceID: snapshot.runtime!.deviceID,
            configuration: snapshot.runtime!.configuration,
            session: nil,
            onboarding: nil,
            activeExecutionID: activeExecutionID
        ),
        quarantine: snapshot.quarantine,
        planDocuments: snapshot.planDocuments,
        reminderDocuments: snapshot.reminderDocuments,
        actionReceipts: snapshot.actionReceipts,
        lifecycleIntervals: snapshot.lifecycleIntervals,
        actionEvents: snapshot.actionEvents,
        deviceIdentities: snapshot.deviceIdentities,
        retentionState: snapshot.retentionState,
        planProposals: snapshot.planProposals
    )
}

private func snapshotChangingPlannedOccurrence(
    _ snapshot: M3DataSnapshot,
    occurrenceID: UUID
) throws -> M3DataSnapshot {
    let document = try #require(snapshot.planDocuments.first)
    let plan = try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
    let replacementRevision = plan.revision + 1
    let replacement = SelectedDayPlan(
        date: plan.date,
        revision: replacementRevision,
        blocks: plan.blocks,
        tombstonedBlockIDs: plan.tombstonedBlockIDs
    )
    return replacingSnapshot(
        snapshot,
        plannedOccurrences: snapshot.plannedOccurrences.map {
            M3PlannedOccurrence(
                occurrenceID: $0.occurrenceID,
                dateKey: $0.dateKey,
                planRevision: replacementRevision,
                kind: $0.kind,
                startsAt: $0.startsAt,
                endsAt: $0.endsAt,
                anchorTimeZoneIdentifier: $0.anchorTimeZoneIdentifier
            )
        },
        planDocuments: [M3PlanDocument(
            dateKey: document.dateKey,
            payload: try JSONEncoder().encode(replacement)
        )],
        reminderDocuments: snapshot.reminderDocuments,
        runtime: snapshot.runtime!
    )
}

private func snapshotChangingConfiguration(
    _ snapshot: M3DataSnapshot
) throws -> M3DataSnapshot {
    let runtime = snapshot.runtime!
    let configuration = try JSONDecoder().decode(
        GentleLoopConfiguration.self,
        from: runtime.configuration
    )
    let changedConfiguration = GentleLoopConfiguration(
        revision: configuration.revision + 1,
        workdayRules: configuration.workdayRules,
        routineCadence: configuration.routineCadence,
        scheduleRules: configuration.scheduleRules,
        interruptionProtection: configuration.interruptionProtection,
        breakExperience: configuration.breakExperience,
        protectedApplications: configuration.protectedApplications,
        workdayCalendar: configuration.workdayCalendar,
        appearance: configuration.appearance
    )
    let changedRuntime = M3RuntimeState(
        deviceID: runtime.deviceID,
        configuration: try JSONEncoder().encode(changedConfiguration),
        session: runtime.session,
        onboarding: runtime.onboarding,
        activeExecutionID: runtime.activeExecutionID,
        sessionRevision: runtime.sessionRevision
    )
    return replacingSnapshot(
        snapshot,
        plannedOccurrences: snapshot.plannedOccurrences,
        planDocuments: snapshot.planDocuments,
        reminderDocuments: snapshot.reminderDocuments,
        runtime: changedRuntime
    )
}

private func snapshotAddingUnrelatedEvent(
    _ snapshot: M3DataSnapshot
) -> M3DataSnapshot {
    M3DataSnapshot(
        plannedOccurrences: snapshot.plannedOccurrences,
        actualIntervals: snapshot.actualIntervals,
        runtime: snapshot.runtime,
        quarantine: snapshot.quarantine,
        planDocuments: snapshot.planDocuments,
        reminderDocuments: snapshot.reminderDocuments,
        actionReceipts: snapshot.actionReceipts,
        lifecycleIntervals: snapshot.lifecycleIntervals,
        actionEvents: snapshot.actionEvents + [
            M3ActionEvent(
                eventID: id(859),
                idempotencyKey: id(860),
                occurredAt: TemporalLabFoundationSample.start,
                kind: "unrelated.test"
            ),
        ],
        deviceIdentities: snapshot.deviceIdentities,
        retentionState: snapshot.retentionState,
        planProposals: snapshot.planProposals
    )
}

private func replacingSnapshot(
    _ snapshot: M3DataSnapshot,
    plannedOccurrences: [M3PlannedOccurrence],
    planDocuments: [M3PlanDocument],
    reminderDocuments: [M3ReminderDocument],
    runtime: M3RuntimeState
) -> M3DataSnapshot {
    M3DataSnapshot(
        plannedOccurrences: plannedOccurrences,
        actualIntervals: snapshot.actualIntervals,
        runtime: runtime,
        quarantine: snapshot.quarantine,
        planDocuments: planDocuments,
        reminderDocuments: reminderDocuments,
        actionReceipts: snapshot.actionReceipts,
        lifecycleIntervals: snapshot.lifecycleIntervals,
        actionEvents: snapshot.actionEvents,
        deviceIdentities: snapshot.deviceIdentities,
        retentionState: snapshot.retentionState,
        planProposals: snapshot.planProposals
    )
}

private func snapshotWithReceipt(
    _ snapshot: M3DataSnapshot,
    receipt: M3ActionReceipt
) -> M3DataSnapshot {
    M3DataSnapshot(
        plannedOccurrences: snapshot.plannedOccurrences,
        actualIntervals: snapshot.actualIntervals,
        runtime: snapshot.runtime,
        quarantine: snapshot.quarantine,
        planDocuments: snapshot.planDocuments,
        reminderDocuments: snapshot.reminderDocuments,
        actionReceipts: [receipt],
        lifecycleIntervals: snapshot.lifecycleIntervals,
        actionEvents: snapshot.actionEvents,
        deviceIdentities: snapshot.deviceIdentities,
        retentionState: snapshot.retentionState,
        planProposals: snapshot.planProposals
    )
}

private func serviceContextForMalformedVersion(
    _ snapshot: M3DataSnapshot
) throws -> M3RuntimeTransitionContext {
    let runtime = try #require(snapshot.runtime)
    let admission = try M3RuntimeActionService.a03Admission(snapshot)
    return M3RuntimeTransitionContext(
        version: 99,
        requestKind: .manualSwitch,
        targetKind: .focus,
        plannedOccurrenceID: nil,
        expectedPredecessor: .noOpenActual,
        deviceID: runtime.deviceID,
        configurationToken: runtime.configuration.base64EncodedString(),
        dateKey: admission.dateKey,
        coverageStartAt: admission.coverage.startAt,
        coverageEndAt: admission.coverage.endAt,
        coverageRuleID: admission.coverage.ruleID,
        coverageRuleRevision: admission.coverage.ruleRevision,
        coverageLocalDayKey: admission.coverage.localDayKey,
        coverageTimeZoneIdentifier: admission.coverage.timeZoneIdentifier,
        coverageUTCOffsetAtStart: admission.coverage.utcOffsetAtStart,
        boundOccurrence: nil
    )
}

private func id(_ value: Int) -> UUID {
    UUID(uuidString: String(format: "A03%05d-0000-0000-0000-000000000000", value))!
}
#endif
