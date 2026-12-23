#if DEBUG
import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M3-A12 Rest presentation Lab")
@MainActor
struct M3RestPresentationLabTests {
    @Test("Off-screen and On-screen switch the same scheduled Rest without restarting its countdown")
    func modeSwitchPreservesExecutionAndCountdown() throws {
        let session = try M3RestPresentationLabSession.open(.scheduledRest)
        defer { session.close() }

        let initialRest = try #require(session.currentActual)
        let executionID = initialRest.executionID
        let plannedIDs = session.actionSession.snapshot.plannedOccurrences
            .map(\.occurrenceID)
        let actualCount = session.actualIntervalCount

        #expect(initialRest.kind == .rest)
        #expect(initialRest.plannedOccurrenceID == M3ManualActionLabScenario.restAID)
        #expect(session.mode == .offScreen)
        #expect(session.remainingSeconds == 3 * 60 - 1)
        #expect(session.breakViewState?.phaseID == executionID)

        session.showOnScreenRest()
        try session.advanceClock(seconds: 1)
        #expect(session.mode == .onScreen)
        #expect(session.remainingSeconds == 3 * 60 - 2)
        #expect(session.currentExecutionID == executionID)

        session.showBreakScreen()
        try session.advanceClock(seconds: 1)
        #expect(session.mode == .offScreen)
        #expect(session.remainingSeconds == 3 * 60 - 3)
        #expect(session.currentExecutionID == executionID)
        #expect(session.actualIntervalCount == actualCount)
        #expect(session.actionSession.snapshot.plannedOccurrences
            .map(\.occurrenceID) == plannedIDs)
        #expect(session.currentActual?.endedAt == nil)
    }

    @Test("Visible refresh uses elapsed timestamps and resynchronizes after a hidden interval")
    func timestampRefreshUsesElapsedDate() throws {
        let session = try M3RestPresentationLabSession.open(.recoveredRest)
        defer { session.close() }
        let initialRest = try #require(session.currentActual)
        let executionID = initialRest.executionID
        let initialTime = session.now
        let initialProjectionCount = session.presentationMetadataProjectionCount
        let initialBoundaryStepCount = session.runtimeBoundaryStepCount
        let visibleSample = session.lastWallTimeSample.addingTimeInterval(2.375)

        #expect(session.mode == .onScreen)

        try session.refreshFromTimestamp(at: visibleSample)

        #expect(abs(session.now.timeIntervalSince(initialTime) - 2.375) < 0.001)
        #expect(session.remainingSeconds == 3 * 60 - 3)
        #expect(session.currentExecutionID == executionID)
        #expect(session.mode == .onScreen)
        #expect(session.presentationMetadataProjectionCount == initialProjectionCount)
        #expect(session.runtimeBoundaryStepCount == initialBoundaryStepCount)

        let resumedSample = visibleSample.addingTimeInterval(8 * 60)
        try session.refreshFromTimestamp(at: resumedSample)

        let resumedRest = try #require(session.currentActual)
        #expect(abs(session.now.timeIntervalSince(initialTime) - (8 * 60 + 2.375)) < 0.001)
        #expect(resumedRest.kind == .rest)
        #expect(resumedRest.plannedOccurrenceID == M3ManualActionLabScenario.restBID)
        #expect(resumedRest.executionID != executionID)
        #expect(session.mode == .offScreen)
        #expect(session.presentationMetadataProjectionCount == initialProjectionCount + 1)
        #expect(session.runtimeBoundaryStepCount == initialBoundaryStepCount + 1)
        #expect(session.actualIntervalCount == 4)
    }

    @Test("Visible countdown ticks reuse cached Rest metadata without reprojecting the snapshot")
    func visibleCountdownTicksReuseSnapshotProjection() throws {
        let session = try M3RestPresentationLabSession.open(.scheduledRest)
        defer { session.close() }
        let initialTime = session.now
        let initialSample = session.lastWallTimeSample
        let snapshot = session.actionSession.snapshot
        let projectionCount = session.presentationMetadataProjectionCount
        let boundaryStepCount = session.runtimeBoundaryStepCount

        for second in 1...8 {
            try session.refreshFromTimestamp(
                at: initialSample.addingTimeInterval(TimeInterval(second))
            )
        }

        #expect(abs(session.now.timeIntervalSince(initialTime) - 8) < 0.001)
        #expect(session.actionSession.snapshot == snapshot)
        #expect(session.presentationMetadataProjectionCount == projectionCount)
        #expect(session.runtimeBoundaryStepCount == boundaryStepCount)
        #expect(session.remainingSeconds == 3 * 60 - 9)
    }

    @Test("Escape route stays local and remains eligible while the card is open")
    func escapeRouteIsScopedAndCancelRestoresIt() throws {
        let session = try M3RestPresentationLabSession.open(.scheduledRest)
        defer { session.close() }
        let escape = BreakPresentationEscapeSession()
        escape.update(isControlDisplay: true)
        func routeIsActive(
            visible: Bool = true,
            focused: Bool = true,
            controlFocused: Bool = false
        ) -> Bool {
            M3RestPresentationLabEscapeRoute.isActive(
                fixtureVisible: visible,
                previewFocused: focused,
                previewControlFocused: controlFocused,
                restActive: session.isRestActive,
                mode: session.mode
            )
        }

        #expect(routeIsActive())
        #expect(!routeIsActive(visible: false))
        #expect(!routeIsActive(focused: false))
        #expect(routeIsActive(focused: false, controlFocused: true))
        #expect(
            !routeIsActive(
                visible: false,
                focused: false,
                controlFocused: true
            )
        )
        #expect(!routeIsActive(focused: false, controlFocused: false))
        escape.handleEscape()
        #expect(escape.showsConfirmationCard)
        #expect(routeIsActive())
        #expect(routeIsActive(focused: false, controlFocused: true))
        #expect(!routeIsActive(focused: false, controlFocused: false))

        escape.cancelConfirmation()
        #expect(!escape.showsConfirmationCard)
        #expect(routeIsActive())
        session.showOnScreenRest()
        #expect(!routeIsActive())
    }

    @Test("Scheduled Rest and Rest Now start Off-screen while a recovery entry starts On-screen")
    func entryModes() throws {
        let scheduled = try M3RestPresentationLabSession.open(.scheduledRest)
        defer { scheduled.close() }
        #expect(scheduled.mode == .offScreen)
        #expect(scheduled.currentActual?.kind == .rest)

        let restNow = try M3RestPresentationLabSession.open(.restNow)
        defer { restNow.close() }
        #expect(restNow.mode == .offScreen)
        #expect(restNow.currentActual?.kind == .rest)

        let recovered = try M3RestPresentationLabSession.open(.recoveredRest)
        defer { recovered.close() }
        #expect(recovered.mode == .onScreen)
        #expect(recovered.currentActual?.kind == .rest)
        #expect(recovered.breakViewState?.phaseID == recovered.currentExecutionID)
    }

    @Test("Esc cancel leaves Off-screen Rest intact and confirmation selects On-screen Rest")
    func escapeConfirmationKeepsTheRestExecution() throws {
        let session = try M3RestPresentationLabSession.open(.scheduledRest)
        defer { session.close() }
        let executionID = try #require(session.currentExecutionID)
        let escape = BreakPresentationEscapeSession()
        escape.update(isControlDisplay: true)

        escape.handleEscape()
        #expect(escape.showsConfirmationCard)
        escape.cancelConfirmation()
        #expect(!escape.showsConfirmationCard)
        #expect(session.mode == .offScreen)
        #expect(session.currentExecutionID == executionID)

        escape.handleEscape()
        #expect(escape.showsConfirmationCard)
        session.showOnScreenRest()
        escape.cancelConfirmation()
        #expect(session.mode == .onScreen)
        #expect(session.currentExecutionID == executionID)
        #expect(session.actualIntervalCount == 2)
    }

    @Test("A11 extensions keep the execution, stop at fifteen minutes, and respect tracking end")
    func extensionCapAndTrackingBoundary() throws {
        let session = try M3RestPresentationLabSession.open(.scheduledRest)
        defer { session.close() }
        let executionID = try #require(session.currentExecutionID)
        let plannedIDs = session.actionSession.snapshot.plannedOccurrences
            .map(\.occurrenceID)

        #expect(session.availableExtensionMinutes == [1, 5])
        try session.extendRest(minutes: 5)
        try session.extendRest(minutes: 5)
        try session.extendRest(minutes: 5)

        #expect(session.currentExecutionID == executionID)
        #expect(session.extensionProgress?.totalSeconds == 15 * 60)
        #expect(session.availableExtensionMinutes.isEmpty)
        #expect(session.nextBoundaryAt
            == M3ManualActionLabScenario.workdayStart.addingTimeInterval(28 * 60))
        #expect(session.actionSession.snapshot.plannedOccurrences
            .map(\.occurrenceID) == plannedIDs)
        #expect(throws: M3RuntimeActionServiceError.invalidAction) {
            try session.extendRest(minutes: 1)
        }

        let trackingEnd = try M3RestPresentationLabSession.open(.trackingEndRest)
        defer { trackingEnd.close() }
        #expect(trackingEnd.availableExtensionMinutes == [1])
        #expect(throws: M3RuntimeActionServiceError.invalidAction) {
            try trackingEnd.extendRest(minutes: 5)
        }
        try trackingEnd.extendRest(minutes: 1)
        #expect(trackingEnd.availableExtensionMinutes.isEmpty)
        #expect(trackingEnd.nextBoundaryAt == M3ManualActionLabScenario.workdayEnd)

        try trackingEnd.advanceClock(seconds: 4 * 60)
        #expect(trackingEnd.now == M3ManualActionLabScenario.workdayEnd)
        #expect(trackingEnd.currentActual == nil)
    }

    @Test("Focus Now closes Rest and starts a real Focus Actual")
    func focusNowStartsRuntimeFocus() throws {
        let session = try M3RestPresentationLabSession.open(.scheduledRest)
        defer { session.close() }
        let rest = try #require(session.currentActual)
        let restID = rest.executionID

        try session.focusNow()

        let focus = try #require(session.currentActual)
        #expect(focus.kind == .focus)
        #expect(focus.executionID != restID)
        #expect(session.breakViewState == nil)
        #expect(session.presentationStatusTitle == "No active Rest · Break Screen not presented")
        #expect(session.actionSession.executionHistory.first {
            $0.executionID == restID
        }?.endedAt == session.now)
        #expect(session.actualIntervalCount == 3)

        let scheduledEnd = try M3RestPresentationLabSession.open(.scheduledRest)
        defer { scheduledEnd.close() }
        try scheduledEnd.advanceClock(seconds: 3 * 60 - 1)
        #expect(scheduledEnd.currentActual?.kind == .focus)
        #expect(scheduledEnd.breakViewState == nil)
        #expect(scheduledEnd.presentationStatusTitle == "No active Rest · Break Screen not presented")
    }
}
#endif
