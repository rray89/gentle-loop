import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing

import GentleLoopCore
import GentleLoopDesign
@testable import GentleLoopMacUI

@Suite("Break presentation state")
@MainActor
struct BreakPresentationStateTests {
    @Test("The visible countdown uses a stable minute-second projection")
    func countdownFormatting() {
        #expect(BreakPresentationPresentation.remainingTime(seconds: 600)
            == "10:00")
        #expect(BreakPresentationPresentation.remainingTime(seconds: 61)
            == "1:01")
        #expect(BreakPresentationPresentation.remainingTime(seconds: 0)
            == "0:00")
        #expect(BreakPresentationPresentation.remainingTime(seconds: -10)
            == "0:00")
    }

    @Test("VoiceOver content order remains phase, time, guidance, then controls")
    func accessibilityOrder() {
        #expect(
            BreakPresentationAccessibilityOrder.phase
                > BreakPresentationAccessibilityOrder.remaining
        )
        #expect(
            BreakPresentationAccessibilityOrder.remaining
                > BreakPresentationAccessibilityOrder.guidance
        )
        #expect(
            BreakPresentationAccessibilityOrder.guidance
                > BreakPresentationAccessibilityOrder.extended
        )
        #expect(
            BreakPresentationAccessibilityOrder.extended
                > BreakPresentationAccessibilityOrder.controls
        )
    }

    @Test("An explicit rest presents without making presentation the rest authority")
    func explicitRestRequestsPresentation() async throws {
        let clock = BreakMutableClock(
            wallTime: Date(timeIntervalSince1970: 20_000),
            continuousSeconds: 500
        )
        let store = GentleLoopAppStore(
            sessionState: emptySessionState(),
            timeline: try emptyTimeline(at: clock.reading.wallTime),
            timeZone: TimeZone(secondsFromGMT: 0)!,
            clock: { clock.reading },
            makeID: UUID.init
        )

        _ = await store.send(.startRest)

        let intentID = try #require(store.sessionState.activeIntent?.id)
        let presentation = try #require(store.breakPresentation())
        #expect(presentation.phaseID == intentID)
        #expect(presentation.remainingSeconds == 600)
        #expect(presentation.guidance == .lookFartherAway)
        #expect(presentation.canExtend)
        #expect(presentation.extensionOptionsMinutes == [1, 5, 10])

        _ = await store.send(.extendRest(by: 5 * 60))

        #expect(store.breakPresentation()?.remainingSeconds == 900)
        #expect(store.breakPresentation()?.isExtended == true)

        _ = await store.send(.extendRest(by: 5 * 60))
        _ = await store.send(.extendRest(by: 5 * 60))

        #expect(store.breakPresentation()?.remainingSeconds == 1_500)
        #expect(store.breakPresentation()?.canExtend == false)

        _ = await store.send(.extendRest(by: 60))

        #expect(store.breakPresentation()?.remainingSeconds == 1_500)

        store.dismissBreakPresentation()

        #expect(store.breakPresentation() == nil)
        #expect(store.sessionState.activeIntent?.id == intentID)
        #expect(store.status().controls.first == .showBreak)

        _ = await store.send(.showBreakPresentation)

        #expect(store.breakPresentation()?.phaseID == intentID)
    }

    @Test("Manual Focus and Rest transitions share one wall-clock boundary")
    func manualFocusAndRestTransitionsShareBoundary() async throws {
        let clock = BreakMutableClock(
            wallTime: Date(timeIntervalSince1970: 21_000),
            continuousSeconds: 500
        )
        let store = GentleLoopAppStore(
            sessionState: emptySessionState(),
            timeline: try emptyTimeline(at: clock.reading.wallTime),
            timeZone: TimeZone(secondsFromGMT: 0)!,
            clock: { clock.reading },
            makeID: UUID.init
        )

        _ = await store.send(.startFocus)
        let focusID = try #require(store.sessionState.activeIntent?.id)
        clock.advance(wallBy: 5, continuousBy: 5.25)
        _ = await store.send(.startRest)

        #expect(store.sessionState.activeIntent?.kind == .timedRest)
        #expect(store.sessionState.activeIntent?.id != focusID)
        #expect(
            store.sessionState.completedIntents.last?.intent.id == focusID
        )
        #expect(
            store.sessionState.completedIntents.last?.reason
                == .replacedByManual
        )
        #expect(
            store.sessionState.completedIntents.last?.endedAt
                == store.sessionState.activeIntent?.startedAt
        )
        #expect(
            store.sessionState.activeIntent?.startedAt
                == clock.reading.wallTime
        )
        #expect(store.breakPresentation() != nil)

        let restID = try #require(store.sessionState.activeIntent?.id)
        clock.advance(wallBy: 5, continuousBy: 5.25)
        _ = await store.send(.startFocus)

        #expect(store.sessionState.activeIntent?.kind == .focus)
        #expect(store.sessionState.activeIntent?.id != restID)
        #expect(
            store.sessionState.completedIntents.last?.intent.id == restID
        )
        #expect(
            store.sessionState.completedIntents.last?.endedAt
                == store.sessionState.activeIntent?.startedAt
        )
        #expect(store.breakPresentation() == nil)
    }

    @Test("A restored rest stays non-immersive until the user asks for its scene")
    func restoredRestDoesNotReplayPresentation() async throws {
        let scopeID = UUID()
        let now = Date(timeIntervalSince1970: 40_000)
        let intent = Intent(
            id: UUID(),
            kind: .timedRest,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: now.addingTimeInterval(-120),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 1_000
                ),
                plannedDuration: 600
            )
        )
        let state = SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
        let reading = ClockReading(
            wallTime: now,
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: 1_120
            )
        )
        let store = GentleLoopAppStore(
            sessionState: state,
            timeline: try emptyTimeline(at: now),
            timeZone: TimeZone(secondsFromGMT: 0)!,
            clock: { reading },
            makeID: UUID.init
        )

        #expect(store.breakPresentation() == nil)
        #expect(store.status().phase == .rest)
        #expect(store.status().controls.first == .showBreak)

        _ = await store.send(.showBreakPresentation)

        #expect(store.breakPresentation()?.phaseID == intent.id)
    }

    @Test("Compact status falls back to a legal one-minute extension")
    func compactStatusUsesAvailableExtension() async throws {
        let scopeID = UUID()
        let now = Date(timeIntervalSince1970: 45_000)
        let intent = Intent(
            id: UUID(),
            kind: .timedRest,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: now,
                continuousStartedAt: ContinuousClockReading(
                    scopeID: scopeID,
                    seconds: 1_000
                ),
                plannedDuration: 21 * 60
            ),
            workdayInstanceID: nil,
            routineOccurrenceID: nil,
            totalExtendedDuration: 11 * 60
        )
        let store = GentleLoopAppStore(
            sessionState: SessionState(
                activeIntent: intent,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            timeline: try emptyTimeline(at: now),
            timeZone: TimeZone(secondsFromGMT: 0)!,
            clock: {
                ClockReading(
                    wallTime: now,
                    continuousTime: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: 1_000
                    )
                )
            },
            breakPresentationIntentID: intent.id,
            makeID: UUID.init
        )

        #expect(store.status().controls.contains(.extend))
        #expect(store.status().restExtensionMinutes == 1)

        _ = await store.send(.extendRest(by: 60))

        #expect(
            store.sessionState.activeIntent?.totalExtendedDuration
                == TimeInterval(12 * 60)
        )
    }

    private func emptySessionState() -> SessionState {
        SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
    }

    private func emptyTimeline(at date: Date) throws -> TodayTimeline {
        try TodayTimeline(
            axisStart: date.addingTimeInterval(-3_600),
            axisEnd: date.addingTimeInterval(3_600),
            observationBoundary: date,
            observedCoverage: .complete,
            segments: [
                TimelineSegment(
                    id: "observed",
                    lane: .observed,
                    category: .activeUse,
                    start: date.addingTimeInterval(-3_600),
                    end: date,
                    disposition: .elapsed
                ),
            ]
        )
    }
}

@Suite("Break presentation overlay hierarchy")
@MainActor
struct BreakPresentationOverlayHierarchyTests {
    @Test("Only the primary ordinary display exposes production controls and the escape card")
    func displayRoleMatrix() {
        let ordinary = breakOverlayState(
            extensionOptionsMinutes: [1, 5, 10]
        )
        let preview = breakOverlayState(
            extensionOptionsMinutes: [],
            isBreakPreview: true
        )

        let ordinaryPrimary = BreakPresentationDisplayPolicy.role(
            isControlDisplay: true,
            state: ordinary
        )
        let ordinarySecondary = BreakPresentationDisplayPolicy.role(
            isControlDisplay: false,
            state: ordinary
        )
        #expect(ordinaryPrimary == .primaryControls)
        #expect(ordinarySecondary == .secondary)
        #expect(ordinaryPrimary.showsProductionControls)
        #expect(ordinaryPrimary.showsEscapeConfirmationCard)
        #expect(!ordinaryPrimary.showsEndControl)
        #expect(ordinarySecondary.showsSecondaryHint)
        #expect(!ordinarySecondary.showsProductionControls)
        #expect(!ordinarySecondary.showsEscapeConfirmationCard)
        #expect(!ordinarySecondary.showsEndControl)

        let previewPrimary = BreakPresentationDisplayPolicy.role(
            isControlDisplay: true,
            state: preview
        )
        let previewSecondary = BreakPresentationDisplayPolicy.role(
            isControlDisplay: false,
            state: preview
        )
        #expect(previewPrimary == .primaryDetached)
        #expect(previewSecondary == .secondaryDetached)
        #expect(previewPrimary.showsEndControl)
        #expect(previewPrimary.usesPrimaryEndStyle)
        #expect(!previewPrimary.showsProductionControls)
        #expect(!previewPrimary.showsEscapeConfirmationCard)
        #expect(previewSecondary.showsEndControl)
        #expect(!previewSecondary.showsProductionControls)
        #expect(!previewSecondary.showsEscapeConfirmationCard)

    }
}

@Suite("Break presentation overlay actions")
@MainActor
struct BreakPresentationOverlayActionTests {
    @Test("The overlay offers exactly Focus Now, legal +1/+5 extensions, and the On-screen switch")
    func productionControlAvailability() {
        #expect(
            BreakPresentationControls.availableActions(
                for: breakOverlayState(
                    extensionOptionsMinutes: [1, 5, 10]
                )
            ) == [
                .focusNow,
                .extendRest(minutes: 1),
                .extendRest(minutes: 5),
                .switchToOnScreenRest,
            ]
        )
        #expect(
            BreakPresentationControls.availableActions(
                for: breakOverlayState(
                    extensionOptionsMinutes: [5, 10]
                )
            ) == [
                .focusNow,
                .extendRest(minutes: 5),
                .switchToOnScreenRest,
            ]
        )
        #expect(
            BreakPresentationControls.availableActions(
                for: breakOverlayState(
                    extensionOptionsMinutes: [10]
                )
            ) == [
                .focusNow,
                .switchToOnScreenRest,
            ]
        )
        #expect(
            BreakPresentationControls.availableActions(
                for: breakOverlayState(
                    extensionOptionsMinutes: []
                )
            ) == [
                .focusNow,
                .switchToOnScreenRest,
            ]
        )
    }

    @Test("Action routing keeps extension, phase-end, and dismissal boundaries")
    func actionRouting() {
        let bridge = BreakPresentationActionBridge()

        #expect(
            bridge.route(.focusNow) == .send(.startFocus)
        )
        #expect(
            bridge.route(.extendRest(minutes: 1))
                == .send(.extendRest(by: 60))
        )
        #expect(
            bridge.route(.extendRest(minutes: 5))
                == .send(.extendRest(by: 300))
        )
        #expect(
            bridge.route(.switchToOnScreenRest)
                == .dismissPresentation
        )
    }
}

@Suite("Break presentation escape confirmation")
@MainActor
struct BreakPresentationEscapeSessionTests {
    @Test("The escape card isolates background interaction and accessibility")
    func escapeCardIsModal() {
        #expect(
            BreakPresentationModalPolicy.backgroundAllowsInteraction(
                confirmationIsPresented: false
            )
        )
        #expect(
            !BreakPresentationModalPolicy.backgroundIsAccessibilityHidden(
                confirmationIsPresented: false
            )
        )
        #expect(
            !BreakPresentationModalPolicy.focusesConfirmationCard(
                confirmationIsPresented: false
            )
        )

        #expect(
            !BreakPresentationModalPolicy.backgroundAllowsInteraction(
                confirmationIsPresented: true
            )
        )
        #expect(
            BreakPresentationModalPolicy.backgroundIsAccessibilityHidden(
                confirmationIsPresented: true
            )
        )
        #expect(
            BreakPresentationModalPolicy.focusesConfirmationCard(
                confirmationIsPresented: true
            )
        )
    }

    @Test("A reconstructed view requests focus for an already-open card")
    func reconstructedOpenCardRequestsAccessibilityFocus() {
        let session = BreakPresentationEscapeSession()
        session.update(isControlDisplay: true)
        session.handleEscape()

        #expect(session.showsConfirmationCard)
        #expect(
            BreakPresentationModalPolicy.focusesConfirmationCard(
                confirmationIsPresented: session.showsConfirmationCard
            )
        )
    }

    @Test("First Escape requests the card and a second Escape cancels it")
    func escapeCardStateMachine() {
        let session = BreakPresentationEscapeSession()
        session.update(isControlDisplay: true)

        session.handleEscape()
        #expect(session.showsConfirmationCard)

        session.handleEscape()
        #expect(!session.showsConfirmationCard)

        session.handleEscape()
        #expect(session.showsConfirmationCard)
        session.cancelConfirmation()
        #expect(!session.showsConfirmationCard)
    }

    @Test("Secondary displays never open the escape card")
    func secondaryDisplaysIgnoreEscape() {
        let session = BreakPresentationEscapeSession()
        session.update(isControlDisplay: false)

        session.handleEscape()
        #expect(!session.showsConfirmationCard)

        session.update(isControlDisplay: true)
        session.handleEscape()
        #expect(session.showsConfirmationCard)

        session.update(isControlDisplay: false)
        #expect(!session.showsConfirmationCard)
    }
}

@Suite("Break presentation on-screen switch")
@MainActor
struct BreakPresentationOnScreenSwitchTests {
    @Test("Switching on-screen dismisses only the overlay and keeps the same Rest occurrence")
    func onScreenSwitchKeepsTheSameRest() async throws {
        let clock = BreakMutableClock(
            wallTime: Date(timeIntervalSince1970: 20_000),
            continuousSeconds: 500
        )
        let store = GentleLoopAppStore(
            sessionState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            timeline: try onScreenSwitchTimeline(
                at: clock.reading.wallTime
            ),
            timeZone: TimeZone(secondsFromGMT: 0)!,
            clock: { clock.reading },
            makeID: UUID.init
        )

        _ = await store.send(.startRest)
        let intentID = try #require(
            store.sessionState.activeIntent?.id
        )
        _ = await store.send(.extendRest(by: 5 * 60))
        #expect(store.breakPresentation()?.remainingSeconds == 900)

        #expect(
            BreakPresentationActionBridge()
                .route(.switchToOnScreenRest)
                == .dismissPresentation
        )

        store.dismissBreakPresentation()

        #expect(store.breakPresentation() == nil)
        #expect(store.sessionState.activeIntent?.id == intentID)
        #expect(
            store.sessionState.activeIntent?.kind == .timedRest
        )
        #expect(
            store.sessionState.activeIntent?.totalExtendedDuration
                == TimeInterval(5 * 60)
        )

        _ = await store.send(.showBreakPresentation)
        let rePresented = try #require(store.breakPresentation())
        #expect(rePresented.phaseID == intentID)
        #expect(rePresented.remainingSeconds == 900)
        #expect(rePresented.isExtended)
    }
}

@Suite("Break presentation Focus Now")
@MainActor
struct BreakPresentationFocusNowTests {
    @Test("Focus Now replaces Rest with an active manual Focus")
    func focusNowStartsManualFocus() async throws {
        let calendar = Calendar(identifier: .gregorian)
        let start = try #require(calendar.date(from: DateComponents(
            timeZone: TimeZone(secondsFromGMT: 0),
            year: 2026,
            month: 7,
            day: 27,
            hour: 10
        )))
        let clock = BreakMutableClock(
            wallTime: start,
            continuousSeconds: 100
        )
        let store = GentleLoopAppStore(
            sessionState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            timeline: try onScreenSwitchTimeline(at: start),
            timeZone: TimeZone(secondsFromGMT: 0)!,
            clock: { clock.reading },
            routineProtection: { .clear },
            workdayRules: DefaultWorkdaySchedule.rules,
            routineCadence: RoutineCadence(
                focusDuration: 60,
                shortRestDuration: 60,
                longRestDuration: 120,
                longRestAfterFocusCount: 3,
                headsUpDuration: 10
            ),
            makeID: UUID.init
        )

        await store.startRuntime()
        clock.advance(by: 70)
        await store.synchronizeRuntime()
        #expect(store.sessionState.activeIntent?.kind == .timedRest)
        #expect(store.sessionState.activeIntent?.source == .routine)

        let route = BreakPresentationActionBridge().route(.focusNow)
        let action = try #require(route.appAction)
        _ = await store.send(action)

        #expect(store.sessionState.activeIntent?.kind == .focus)
        #expect(store.sessionState.activeIntent?.source == .manual)
        #expect(store.sessionState.activeRoutineRest == nil)
    }
}

@Suite("System break presentation window")
@MainActor
struct SystemBreakPresentationWindowTests {
    @Test("The phase window stays below system UI and releases hosted content")
    func safeWindowContract() {
        var escapeCount = 0
        let hostedContent: WeakReference<NSViewController> =
            autoreleasepool {
                let window = SystemBreakPresentationWindow(
                    displayID: 7,
                    frame: CGRect(
                        x: 0,
                        y: 0,
                        width: 1_280,
                        height: 800
                    ),
                    makeContent: { isControlDisplay in
                        AnyView(
                            Text(
                                isControlDisplay
                                    ? "Control" : "Secondary"
                            )
                        )
                    },
                    onEmergencyEscape: {
                        escapeCount += 1
                    }
                )

                #expect(window.styleMask == [.borderless])
                #expect(window.level == .modalPanel)
                #expect(
                    window.level.rawValue
                        < NSWindow.Level.mainMenu.rawValue
                )
                #expect(
                    window.collectionBehavior.contains(
                        .canJoinAllSpaces
                    )
                )
                #expect(
                    window.collectionBehavior.contains(
                        .fullScreenAuxiliary
                    )
                )
                #expect(!window.hidesOnDeactivate)
                #expect(!window.isReleasedWhenClosed)
                #expect(window.contentViewController != nil)
                let hostedContent = WeakReference(
                    window.contentViewController
                )

                window.cancelOperation(nil)
                #expect(escapeCount == 0)
                #expect(!window.canBecomeKey)
                window.update(frame: window.frame, isControlDisplay: true)
                #expect(window.canBecomeKey)
                window.cancelOperation(nil)
                #expect(escapeCount == 1)
                window.relinquishControl()
                window.cancelOperation(nil)
                #expect(escapeCount == 1)
                #expect(!window.canBecomeKey)

                window.closeAndRelease()
                #expect(window.contentViewController == nil)
                return hostedContent
            }

        #expect(hostedContent.value == nil)
    }

    @Test("System UI insets are the edges the menu bar and the Dock cover")
    func systemUIInsets() {
        // A display to the left of the main one, with the menu bar on top.
        let frame = CGRect(x: -1_920, y: 100, width: 1_920, height: 1_080)
        func insets(_ visibleFrame: CGRect) -> EdgeInsets {
            SystemBreakPresentationDisplays.systemUIInsets(
                frame: frame,
                visibleFrame: visibleFrame
            )
        }

        #expect(insets(frame) == EdgeInsets())
        #expect(
            insets(CGRect(x: -1_920, y: 194, width: 1_920, height: 956))
                == EdgeInsets(top: 30, leading: 0, bottom: 94, trailing: 0)
        )
        #expect(
            insets(CGRect(x: -1_840, y: 100, width: 1_840, height: 1_050))
                == EdgeInsets(top: 30, leading: 80, bottom: 0, trailing: 0)
        )
        #expect(
            insets(CGRect(x: -1_920, y: 100, width: 1_840, height: 1_050))
                == EdgeInsets(top: 30, leading: 0, bottom: 0, trailing: 80)
        )
    }
}

@Suite("Break presentation display coordination")
@MainActor
struct BreakPresentationCoordinatorTests {
    @Test("Mirrored and duplicate physical screens become one logical surface")
    func displayCatalogUsesLogicalDisplays() {
        let candidates = [
            BreakPresentationDisplayCandidate(
                id: 1,
                frame: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
                isPrimary: true,
                mirrorsDisplayID: nil
            ),
            BreakPresentationDisplayCandidate(
                id: 2,
                frame: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
                isPrimary: false,
                mirrorsDisplayID: 1
            ),
            BreakPresentationDisplayCandidate(
                id: 1,
                frame: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
                isPrimary: false,
                mirrorsDisplayID: nil
            ),
            BreakPresentationDisplayCandidate(
                id: 3,
                frame: CGRect(
                    x: 1_920,
                    y: 0,
                    width: 2_560,
                    height: 1_440
                ),
                isPrimary: false,
                mirrorsDisplayID: nil
            ),
        ]

        let displays = BreakPresentationDisplayCatalog.logicalDisplays(
            from: candidates
        )

        #expect(displays.map(\.id) == [1, 3])
        #expect(displays.first?.isPrimary == true)
    }

    @Test("Main-display selection keeps one deterministic control surface")
    func mainDisplaySelection() {
        let displays = [
            Self.display(1),
            Self.display(2, primary: true),
            Self.display(3),
        ]

        #expect(
            BreakPresentationDisplayCatalog.select(
                displays,
                for: .allDisplays
            ).map(\.id) == [1, 2, 3]
        )
        #expect(
            BreakPresentationDisplayCatalog.select(
                displays,
                for: .mainDisplay
            ).map(\.id) == [2]
        )
    }

    @Test("Repeated reconciliation owns one window per logical display")
    func repeatedReconciliationDoesNotDuplicateWindows() {
        let rig = BreakCoordinatorRig(displays: [
            Self.display(1, primary: true),
            Self.display(2),
        ])
        let phaseID = UUID()

        rig.coordinator.present(phaseID: phaseID)
        rig.coordinator.present(phaseID: phaseID)
        rig.coordinator.reconcile()

        #expect(rig.windows.count == 2)
        #expect(rig.windows.map { $0.displayID }.sorted() == [1, 2])
        #expect(
            rig.windows.filter { $0.isControlDisplay }
                .map { $0.displayID } == [1]
        )
        #expect(rig.focus.captureCount == 1)
        #expect(rig.focus.activationCount == 1)
    }

    @Test("Hot plug adds and removes only the affected display")
    func hotPlugReconcilesAffectedWindows() {
        let rig = BreakCoordinatorRig(displays: [
            Self.display(1, primary: true),
            Self.display(2),
        ])
        rig.coordinator.present(phaseID: UUID())
        let originalFirstWindow = rig.window(for: 1)

        rig.displays = [
            Self.display(1, primary: true),
            Self.display(2),
            Self.display(3),
        ]
        rig.coordinator.reconcile()

        #expect(rig.windows.count == 3)
        #expect(rig.window(for: 1) === originalFirstWindow)

        rig.displays = [
            Self.display(1, primary: true),
            Self.display(3),
        ]
        rig.coordinator.reconcile()

        #expect(rig.window(for: 2).closeCount == 1)
        #expect(
            rig.openWindows.map { $0.displayID }.sorted() == [1, 3]
        )
        #expect(rig.focus.captureCount == 1)
    }

    @Test("The escape path moves before a lost control window closes")
    func controlMovesBeforeOldWindowCloses() {
        let rig = BreakCoordinatorRig(displays: [
            Self.display(1, primary: true),
            Self.display(2),
        ])
        rig.coordinator.present(phaseID: UUID())
        rig.events.removeAll()

        rig.displays = [Self.display(2, primary: true)]
        rig.coordinator.reconcile()

        let promoteIndex = rig.events.firstIndex(
            of: "update:2:control"
        )
        let closeIndex = rig.events.firstIndex(of: "close:1")
        #expect(promoteIndex != nil)
        #expect(closeIndex != nil)
        if let promoteIndex, let closeIndex {
            #expect(promoteIndex < closeIndex)
        }
        #expect(rig.window(for: 2).isControlDisplay)
    }

    @Test("Dismissal is idempotent and releases every hosted surface")
    func dismissalIsIdempotent() {
        let rig = BreakCoordinatorRig(displays: [
            Self.display(1, primary: true),
            Self.display(2),
        ])
        rig.coordinator.present(phaseID: UUID())

        rig.coordinator.dismiss(restoreFocus: true)
        rig.coordinator.dismiss(restoreFocus: true)

        #expect(rig.windows.allSatisfy { $0.closeCount == 1 })
        #expect(rig.windows.allSatisfy { $0.didReleaseContent })
        #expect(rig.focus.restoreCount == 1)
        #expect(rig.coordinator.presentedPhaseID == nil)
    }

    @Test("Losing every display tears down once without forcing focus")
    func losingEveryDisplayTearsDown() {
        let rig = BreakCoordinatorRig(displays: [
            Self.display(1, primary: true),
        ])
        rig.coordinator.present(phaseID: UUID())

        rig.displays = []
        rig.coordinator.reconcile()
        rig.coordinator.reconcile()

        #expect(rig.window(for: 1).closeCount == 1)
        #expect(rig.coordinator.presentedPhaseID == nil)
        #expect(rig.focus.restoreCount == 0)
        #expect(rig.unavailableCount == 1)
    }

    private static func display(
        _ id: UInt32,
        primary: Bool = false
    ) -> BreakPresentationDisplay {
        BreakPresentationDisplay(
            id: id,
            frame: CGRect(
                x: CGFloat(id - 1) * 1_920,
                y: 0,
                width: 1_920,
                height: 1_080
            ),
            isPrimary: primary
        )
    }
}

@Suite("Break presentation lifecycle")
@MainActor
struct BreakPresentationLifecycleTests {
    @Test("The optional opening sound plays once per presented phase")
    func optionalOpeningSoundPlaysOnce() async throws {
        let rig = try BreakLifecycleRig(soundEnabled: true)

        _ = await rig.store.send(.startRest)
        await settleObservation()
        await settleObservation()

        #expect(rig.soundPlayer.playCount == 1)
    }

    @Test("The default silent experience never plays an opening sound")
    func silentExperienceStaysSilent() async throws {
        let rig = try BreakLifecycleRig(soundEnabled: false)

        _ = await rig.store.send(.startRest)
        await settleObservation()

        #expect(rig.soundPlayer.playCount == 0)
    }

    @Test("An onboarding preview uses the staged presentation experience")
    func onboardingPreviewUsesStagedExperience() async throws {
        let rig = try BreakLifecycleRig(
            soundEnabled: false,
            onboardingIsCompleted: false
        )
        var progress = rig.store.onboardingProgress
        progress.breakExperience = BreakExperienceConfiguration(
            enforcementStyle: .immersive,
            soundEnabled: true,
            displaySelection: .mainDisplay
        )
        try await rig.store.saveOnboardingProgress(progress)

        _ = await rig.store.send(.startBreakPreview)
        await settleObservation()
        await settleObservation()

        #expect(rig.soundPlayer.playCount == 1)
        #expect(
            rig.store.breakPresentationExperience.displaySelection
                == .mainDisplay
        )
        #expect(
            rig.store.configuration.breakExperience.displaySelection
                == .allDisplays
        )
    }

    @Test("Session resignation hides the scene without ending or replaying the rest")
    func sessionResignationDismissesWithoutReplay() async throws {
        let workspaceCenter = NotificationCenter()
        let systemCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let rig = try BreakLifecycleRig(
            workspaceCenter: workspaceCenter,
            systemCenter: systemCenter,
            distributedCenter: distributedCenter
        )
        _ = await rig.store.send(.startRest)
        await settleObservation()

        #expect(rig.coordinator.presentCalls.count == 1)
        let intentID = try #require(rig.store.sessionState.activeIntent?.id)

        workspaceCenter.post(
            name: NSWorkspace.sessionDidResignActiveNotification,
            object: nil
        )
        await settleObservation()

        #expect(
            rig.coordinator.dismissCalls.last == false
        )
        #expect(rig.store.breakPresentation() == nil)
        #expect(rig.store.sessionState.activeIntent?.id == intentID)

        workspaceCenter.post(
            name: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil
        )
        await settleObservation()

        #expect(rig.coordinator.presentCalls.count == 1)
        #expect(rig.store.status().controls.first == .showBreak)
    }

    @Test("Screen saver start hides the scene without ending the rest")
    func screenSaverStartDismissesWithoutEndingRest() async throws {
        let workspaceCenter = NotificationCenter()
        let systemCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let rig = try BreakLifecycleRig(
            workspaceCenter: workspaceCenter,
            systemCenter: systemCenter,
            distributedCenter: distributedCenter
        )
        _ = await rig.store.send(.startRest)
        await settleObservation()
        let intentID = try #require(
            rig.store.sessionState.activeIntent?.id
        )

        distributedCenter.post(
            name: SystemBreakPresentationMonitor
                .screenSaverDidStartNotification,
            object: nil
        )
        await settleObservation()

        #expect(rig.coordinator.dismissCalls.last == false)
        #expect(rig.store.breakPresentation() == nil)
        #expect(rig.store.sessionState.activeIntent?.id == intentID)
    }

    @Test("A display change reconciles while an explicit scene is visible")
    func displayChangeReconcilesVisibleScene() async throws {
        let workspaceCenter = NotificationCenter()
        let systemCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let rig = try BreakLifecycleRig(
            workspaceCenter: workspaceCenter,
            systemCenter: systemCenter,
            distributedCenter: distributedCenter
        )
        _ = await rig.store.send(.startRest)
        await settleObservation()

        systemCenter.post(
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        #expect(rig.coordinator.reconcileCount == 1)
    }

    @Test("Ending the phase restores focus exactly once")
    func endingPhaseRestoresFocus() async throws {
        let rig = try BreakLifecycleRig()
        _ = await rig.store.send(.startRest)
        await settleObservation()

        _ = await rig.store.send(.endCurrentPhase)
        await settleObservation()
        rig.monitor.stop()

        #expect(rig.coordinator.dismissCalls == [true])
    }

    private func settleObservation() async {
        await Task.yield()
        await Task.yield()
    }
}

@Suite("Break presentation fixture", .enabled(if: AppBuildCapabilities.allowsFixtures, "Requires the Debug-only fixture bootstrap"))
@MainActor
struct BreakPresentationFixtureTests {
    @Test("The Debug fixture hosts the production break view with a rest phase")
    func deterministicBreakFixture() throws {
        let storeURL = URL(
            fileURLWithPath: "/private/tmp/gentle-loop-break-fixture"
        )
        let configuration = try AppLaunchConfiguration.resolve(
            arguments: [
                "Gentle Loop",
                "--gl-ui-testing",
                "--gl-host", "break",
                "--gl-fixture", "rest-afternoon",
                "--gl-time", "2026-07-26T21:18:00Z",
                "--gl-time-zone", "America/Vancouver",
                "--gl-appearance", "light",
                "--gl-reduce-motion", "true",
                "--gl-temporary-store", storeURL.path,
            ],
            allowsFixtures: true
        )
        let bootstrap = try AppBootstrap.make(
            configuration: configuration,
            liveClock: {
                ClockReading(
                    wallTime: Date(timeIntervalSince1970: 0),
                    continuousTime: ContinuousClockReading(
                        scopeID: UUID(),
                        seconds: 0
                    )
                )
            },
            liveTimeZone: TimeZone(secondsFromGMT: 0)!,
            makeID: UUID.init
        )

        #expect(bootstrap.host == .breakPresentation)
        #expect(bootstrap.store.status().phase == .rest)
        #expect(
            bootstrap.store.breakPresentation()?.remainingSeconds == 600
        )
        #expect(bootstrap.accessibility.reduceMotion)
    }
}

@MainActor
private final class BreakCoordinatorRig {
    var displays: [BreakPresentationDisplay]
    var events: [String] = []
    var unavailableCount = 0
    let focus = RecordingBreakFocusManager()
    private(set) var windows: [RecordingBreakWindow] = []
    lazy var coordinator = BreakPresentationWindowCoordinator(
        displays: { [unowned self] in displays },
        makeWindow: { [unowned self] display in
            let window = RecordingBreakWindow(
                displayID: display.id,
                events: { [unowned self] event in
                    events.append(event)
                }
            )
            windows.append(window)
            return window
        },
        focusManager: focus,
        onPresentationUnavailable: { [unowned self] in
            unavailableCount += 1
        }
    )

    var openWindows: [RecordingBreakWindow] {
        windows.filter { $0.closeCount == 0 }
    }

    init(displays: [BreakPresentationDisplay]) {
        self.displays = displays
    }

    func window(for displayID: UInt32) -> RecordingBreakWindow {
        windows.last { $0.displayID == displayID }!
    }
}

@MainActor
private final class BreakLifecycleRig {
    let store: GentleLoopAppStore
    let coordinator = RecordingBreakCoordinator()
    let soundPlayer = RecordingBreakSoundPlayer()
    let monitor: SystemBreakPresentationMonitor

    init(
        workspaceCenter: NotificationCenter = NotificationCenter(),
        systemCenter: NotificationCenter = NotificationCenter(),
        distributedCenter: NotificationCenter = NotificationCenter(),
        soundEnabled: Bool = false,
        onboardingIsCompleted: Bool = true
    ) throws {
        let now = Date(timeIntervalSince1970: 50_000)
        let reading = ClockReading(
            wallTime: now,
            continuousTime: ContinuousClockReading(
                scopeID: UUID(),
                seconds: 500
            )
        )
        var configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        configuration.breakExperience.soundEnabled = soundEnabled
        let onboardingProgress = onboardingIsCompleted
            ? OnboardingProgress.completed(
                configuration: configuration,
                launchAtLoginEnabled: false
            )
            : OnboardingProgress.fresh(
                configuration: configuration,
                launchAtLoginEnabled: false
            )
        store = GentleLoopAppStore(
            sessionState: SessionState(
                activeIntent: nil,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            timeline: try TodayTimeline(
                axisStart: now.addingTimeInterval(-60),
                axisEnd: now.addingTimeInterval(3_600),
                observationBoundary: now,
                observedCoverage: .complete,
                segments: [
                    TimelineSegment(
                        id: "active",
                        lane: .observed,
                        category: .activeUse,
                        start: now.addingTimeInterval(-60),
                        end: now,
                        disposition: .elapsed
                    ),
                ]
            ),
            timeZone: TimeZone(secondsFromGMT: 0)!,
            clock: { reading },
            configuration: configuration,
            onboardingProgress: onboardingProgress,
            makeID: UUID.init
        )
        monitor = SystemBreakPresentationMonitor(
            store: store,
            coordinator: coordinator,
            workspaceCenter: workspaceCenter,
            systemCenter: systemCenter,
            distributedCenter: distributedCenter,
            soundPlayer: soundPlayer
        )
    }
}

@MainActor
private final class RecordingBreakSoundPlayer:
    BreakPresentationSoundPlaying
{
    private(set) var playCount = 0

    func playOpeningSound() {
        playCount += 1
    }
}

@MainActor
private final class RecordingBreakCoordinator:
    BreakPresentationCoordinating
{
    private(set) var presentCalls: [UUID] = []
    private(set) var reconcileCount = 0
    private(set) var dismissCalls: [Bool] = []
    private(set) var presentedPhaseID: UUID?

    func present(phaseID: UUID) {
        presentCalls.append(phaseID)
        presentedPhaseID = phaseID
    }

    func reconcile() {
        reconcileCount += 1
    }

    func dismiss(restoreFocus: Bool) {
        dismissCalls.append(restoreFocus)
        presentedPhaseID = nil
    }
}

@MainActor
private final class RecordingBreakWindow:
    BreakPresentationWindowManaging
{
    let displayID: UInt32
    private let record: (String) -> Void
    private(set) var isControlDisplay = false
    private(set) var closeCount = 0
    private(set) var didReleaseContent = false

    init(
        displayID: UInt32,
        events: @escaping (String) -> Void
    ) {
        self.displayID = displayID
        record = events
    }

    func update(frame: CGRect, isControlDisplay: Bool) {
        self.isControlDisplay = isControlDisplay
        record(
            "update:\(displayID):"
                + (isControlDisplay ? "control" : "secondary")
        )
    }

    func orderFront(makeKey: Bool) {
        record("show:\(displayID):\(makeKey)")
    }

    func relinquishControl() {
        isControlDisplay = false
        record("relinquish:\(displayID)")
    }

    func closeAndRelease() {
        closeCount += 1
        didReleaseContent = true
        record("close:\(displayID)")
    }
}

private final class WeakReference<Value: AnyObject> {
    weak var value: Value?

    init(_ value: Value?) {
        self.value = value
    }
}

@MainActor
private final class RecordingBreakFocusManager:
    BreakPresentationFocusManaging
{
    private(set) var captureCount = 0
    private(set) var activationCount = 0
    private(set) var restoreCount = 0

    func capturePriorApplication() {
        captureCount += 1
    }

    func activatePresentation() {
        activationCount += 1
    }

    func restorePriorApplicationIfAppropriate() {
        restoreCount += 1
    }
}

private final class BreakMutableClock: @unchecked Sendable {
    private let scopeID = UUID()
    private var wallTime: Date
    private var continuousSeconds: TimeInterval

    var reading: ClockReading {
        ClockReading(
            wallTime: wallTime,
            continuousTime: ContinuousClockReading(
                scopeID: scopeID,
                seconds: continuousSeconds
            )
        )
    }

    init(
        wallTime: Date,
        continuousSeconds: TimeInterval
    ) {
        self.wallTime = wallTime
        self.continuousSeconds = continuousSeconds
    }

    func advance(by seconds: TimeInterval) {
        wallTime = wallTime.addingTimeInterval(seconds)
        continuousSeconds += seconds
    }

    func advance(
        wallBy wallSeconds: TimeInterval,
        continuousBy continuousSeconds: TimeInterval
    ) {
        wallTime = wallTime.addingTimeInterval(wallSeconds)
        self.continuousSeconds += continuousSeconds
    }
}

private extension BreakPresentationRoute {
    var appAction: AppAction? {
        guard case let .send(action) = self else {
            return nil
        }
        return action
    }
}

private func breakOverlayState(
    extensionOptionsMinutes: [Int],
    isBreakPreview: Bool = false
) -> BreakPresentationViewState {
    BreakPresentationViewState(
        phaseID: UUID(),
        remainingSeconds: 600,
        guidance: .lookFartherAway,
        extensionOptionsMinutes: extensionOptionsMinutes,
        isExtended: false,
        ambientSnapshot: AmbientSnapshotResolver.resolve(
            at: Date(timeIntervalSince1970: 20_000),
            timeZone: TimeZone(secondsFromGMT: 0)!
        ),
        isBreakPreview: isBreakPreview
    )
}

private func onScreenSwitchTimeline(
    at date: Date
) throws -> TodayTimeline {
    try TodayTimeline(
        axisStart: date.addingTimeInterval(-3_600),
        axisEnd: date.addingTimeInterval(3_600),
        observationBoundary: date,
        observedCoverage: .complete,
        segments: [
            TimelineSegment(
                id: "observed",
                lane: .observed,
                category: .activeUse,
                start: date.addingTimeInterval(-3_600),
                end: date,
                disposition: .elapsed
            ),
        ]
    )
}
