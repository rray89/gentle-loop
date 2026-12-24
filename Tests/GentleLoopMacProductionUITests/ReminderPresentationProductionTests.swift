import AppKit
import XCTest
import SwiftUI
import UserNotifications

import GentleLoopCore
@testable import GentleLoopMacUI

@MainActor
final class ReminderPresentationProductionTests: XCTestCase {
    func testPresentationPollingIsFastOnlyWhileASurfaceIsActive() {
        XCTAssertEqual(
            SelectedDayPlanReminderPresentationCoordinator.refreshInterval(
                for: .hidden
            ),
            1
        )
        for phase in [
            SelectedDayPlanReminderInteractionPhase.quickHeadsUp,
            .trackingAction,
            .frozenAction,
        ] {
            XCTAssertEqual(
                SelectedDayPlanReminderPresentationCoordinator.refreshInterval(
                    for: phase
                ),
                0.05
            )
        }
    }

    func testPresentationRefreshTimerRunsDuringAppKitEventTracking() throws {
        let root = URL(
            fileURLWithPath: "/private/tmp/gentle-loop-reminder-timer-\(UUID())",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let reminder = try makeReminderCoordinator(root: root)
        try reminder.refresh(at: reminderDate(hour: 13, minute: 55))
        var pointerReadCount = 0
        let presentation = SelectedDayPlanReminderPresentationCoordinator(
            reminder: reminder,
            notificationFallback: SelectedDayPlanReminderNotificationFallback(
                delivery: ProductionReminderNotificationDelivery()
            ),
            pointerContext: {
                pointerReadCount += 1
                return SelectedDayPlanReminderPointerContext(
                    pointer: CGPoint(x: 700, y: 450),
                    visibleFrame: CGRect(x: 0, y: 0, width: 1_440, height: 900)
                )
            },
            monotonicClock: { 0 }
        )
        presentation.start()
        defer { presentation.stop() }
        let readsAfterStart = pointerReadCount

        // The loop ends at the first timer refresh. The limit only bounds a
        // failure, and leaves room for a CI machine that stalls for seconds.
        let deadline = Date(timeIntervalSinceNow: 10)
        while Date() < deadline, pointerReadCount == readsAfterStart {
            RunLoop.main.run(mode: .eventTracking, before: deadline)
        }

        XCTAssertGreaterThan(
            pointerReadCount,
            readsAfterStart,
            "Menu and mouse tracking must not pause reminder movement or deadlines."
        )
    }

    func testQueuedTimerRefreshCannotReopenAfterStop() async throws {
        let root = URL(
            fileURLWithPath: "/private/tmp/gentle-loop-reminder-stop-\(UUID())",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let reminder = try makeReminderCoordinator(root: root)
        try reminder.refresh(at: reminderDate(hour: 13, minute: 55))
        var pointerReadCount = 0
        let presentation = SelectedDayPlanReminderPresentationCoordinator(
            reminder: reminder,
            notificationFallback: SelectedDayPlanReminderNotificationFallback(
                delivery: ProductionReminderNotificationDelivery()
            ),
            pointerContext: {
                pointerReadCount += 1
                return SelectedDayPlanReminderPointerContext(
                    pointer: CGPoint(x: 700, y: 450),
                    visibleFrame: CGRect(x: 0, y: 0, width: 1_440, height: 900)
                )
            },
            monotonicClock: { 0 }
        )
        presentation.start()
        let readsBeforeStop = pointerReadCount

        presentation.enqueueRefreshFromTimer()
        presentation.stop()
        for _ in 0..<3 {
            await Task.yield()
        }

        XCTAssertEqual(pointerReadCount, readsBeforeStop)
        XCTAssertEqual(presentation.interactionSnapshot.phase, .hidden)
        XCTAssertNil(presentation.interactionSnapshot.placement)
    }

    func testCompanionCardUsesCompactReadableHeadsUpAndActionSizes() {
        XCTAssertEqual(
            SelectedDayPlanReminderSurfaceLayout.companionSize(for: .headsUp),
            CGSize(width: 260, height: 76)
        )
        XCTAssertEqual(
            SelectedDayPlanReminderSurfaceLayout.companionSize(for: .actionPrompt),
            CGSize(width: 260, height: 76),
            "The initial actionable prompt must stay compact while it follows the pointer."
        )
        XCTAssertLessThan(
            SelectedDayPlanReminderSurfaceLayout.companionSize(for: .headsUp).width,
            340,
            "The non-actionable reminder must remain a compact card, not a detached large panel."
        )
        XCTAssertEqual(
            SelectedDayPlanReminderSurfaceLayout.toastSize(for: .headsUp),
            CGSize(width: 240, height: 68)
        )
        XCTAssertEqual(
            SelectedDayPlanReminderSurfaceLayout.toastSize(for: .actionPrompt),
            CGSize(width: 240, height: 68)
        )
    }

    func testActionPromptFollowsMovementThenFreezesAfterOneStationarySecond() {
        var state = SelectedDayPlanReminderInteractionState()
        let visibleFrame = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let initial = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: CGPoint(x: 500, y: 400),
            visibleFrame: visibleFrame,
            now: 0
        )

        XCTAssertEqual(initial.phase, .trackingAction)
        XCTAssertFalse(initial.showsActions)
        let initialFrame = try! XCTUnwrap(initial.placement?.frame)

        let moved = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: CGPoint(x: 620, y: 420),
            visibleFrame: visibleFrame,
            now: 0.75
        )
        XCTAssertEqual(moved.phase, .trackingAction)
        XCTAssertNotEqual(moved.placement?.frame, initialFrame)

        let notYetStill = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: CGPoint(x: 620, y: 420),
            visibleFrame: visibleFrame,
            now: 1.74
        )
        XCTAssertEqual(notYetStill.phase, .trackingAction)
        XCTAssertFalse(notYetStill.showsActions)

        let frozen = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: CGPoint(x: 620, y: 420),
            visibleFrame: visibleFrame,
            now: 1.75
        )
        XCTAssertEqual(frozen.phase, .frozenAction)
        XCTAssertTrue(frozen.showsActions)
        XCTAssertEqual(
            frozen.placement?.frame.size,
            SelectedDayPlanReminderSurfaceLayout.expandedCompanionSize,
            "Freezing must expand the compact tracking card so all three actions fit."
        )
        let frozenPlacement = frozen.placement

        let pointerMovedAfterFreeze = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: CGPoint(x: 1_100, y: 700),
            visibleFrame: visibleFrame,
            now: 2
        )
        XCTAssertEqual(pointerMovedAfterFreeze.phase, .frozenAction)
        XCTAssertEqual(pointerMovedAfterFreeze.placement, frozenPlacement)
    }

    func testHeadsUpFollowsPointerThenExpiresAsANoninteractiveQuickReminder() {
        var state = SelectedDayPlanReminderInteractionState()
        let visibleFrame = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let initial = state.advance(
            presentation: .headsUp,
            transitionIdentifier: "transition-a",
            pointer: CGPoint(x: 400, y: 300),
            visibleFrame: visibleFrame,
            now: 10
        )
        XCTAssertEqual(initial.phase, .quickHeadsUp)
        XCTAssertFalse(initial.showsActions)

        let followed = state.advance(
            presentation: .headsUp,
            transitionIdentifier: "transition-a",
            pointer: CGPoint(x: 700, y: 500),
            visibleFrame: visibleFrame,
            now: 13.99
        )
        XCTAssertEqual(followed.phase, .quickHeadsUp)
        XCTAssertNotEqual(followed.placement, initial.placement)

        let expired = state.advance(
            presentation: .headsUp,
            transitionIdentifier: "transition-a",
            pointer: CGPoint(x: 700, y: 500),
            visibleFrame: visibleFrame,
            now: 14
        )
        XCTAssertEqual(expired.phase, .hidden)
        XCTAssertNil(expired.placement)
        XCTAssertFalse(expired.showsActions)
    }

    func testMovingPointerTimesOutAfterTwelveSecondsAndWaitsForFinalReminder() {
        var state = SelectedDayPlanReminderInteractionState()
        let visibleFrame = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        _ = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: CGPoint(x: 300, y: 300),
            visibleFrame: visibleFrame,
            now: 0
        )
        let stillMoving = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: CGPoint(x: 900, y: 500),
            visibleFrame: visibleFrame,
            now: 11.99
        )
        XCTAssertEqual(stillMoving.phase, .trackingAction)

        let timedOut = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: CGPoint(x: 901, y: 500),
            visibleFrame: visibleFrame,
            now: 12
        )
        XCTAssertEqual(timedOut.phase, .hidden)
        XCTAssertNil(timedOut.placement)

        let sameAttemptStaysHidden = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: CGPoint(x: 901, y: 500),
            visibleFrame: visibleFrame,
            now: 30
        )
        XCTAssertEqual(sameAttemptStaysHidden.phase, .hidden)

        let finalReminderRetriesOnce = state.advance(
            presentation: .finalActionPrompt,
            transitionIdentifier: "transition-a",
            pointer: CGPoint(x: 901, y: 500),
            visibleFrame: visibleFrame,
            now: 300
        )
        XCTAssertEqual(finalReminderRetriesOnce.phase, .trackingAction)
        XCTAssertFalse(finalReminderRetriesOnce.showsActions)
    }

    func testANewTransitionIdentifierGetsAFreshActionOpportunity() {
        var state = SelectedDayPlanReminderInteractionState()
        let visibleFrame = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        _ = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: CGPoint(x: 300, y: 300),
            visibleFrame: visibleFrame,
            now: 0
        )
        XCTAssertEqual(
            state.advance(
                presentation: .actionPrompt,
                transitionIdentifier: "transition-a",
                pointer: CGPoint(x: 700, y: 500),
                visibleFrame: visibleFrame,
                now: 12
            ).phase,
            .hidden
        )

        XCTAssertEqual(
            state.advance(
                presentation: .actionPrompt,
                transitionIdentifier: "transition-b",
                pointer: CGPoint(x: 700, y: 500),
                visibleFrame: visibleFrame,
                now: 13
            ).phase,
            .trackingAction
        )
    }

    func testFrozenActionWindowExpiresAndFinalNoResponseDoesNotReopen() {
        var state = SelectedDayPlanReminderInteractionState()
        let visibleFrame = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let pointer = CGPoint(x: 700, y: 450)
        _ = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: pointer,
            visibleFrame: visibleFrame,
            now: 0
        )
        let firstFrozen = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: pointer,
            visibleFrame: visibleFrame,
            now: 1
        )
        XCTAssertEqual(firstFrozen.phase, .frozenAction)

        XCTAssertEqual(
            state.advance(
                presentation: .actionPrompt,
                transitionIdentifier: "transition-a",
                pointer: pointer,
                visibleFrame: visibleFrame,
                now: 12.99
            ).phase,
            .frozenAction
        )
        XCTAssertEqual(
            state.advance(
                presentation: .actionPrompt,
                transitionIdentifier: "transition-a",
                pointer: pointer,
                visibleFrame: visibleFrame,
                now: 13
            ).phase,
            .hidden
        )

        _ = state.advance(
            presentation: .finalActionPrompt,
            transitionIdentifier: "transition-a",
            pointer: pointer,
            visibleFrame: visibleFrame,
            now: 300
        )
        XCTAssertEqual(
            state.advance(
                presentation: .finalActionPrompt,
                transitionIdentifier: "transition-a",
                pointer: pointer,
                visibleFrame: visibleFrame,
                now: 301
            ).phase,
            .frozenAction
        )
        XCTAssertEqual(
            state.advance(
                presentation: .finalActionPrompt,
                transitionIdentifier: "transition-a",
                pointer: pointer,
                visibleFrame: visibleFrame,
                now: 313
            ).phase,
            .hidden
        )
        XCTAssertEqual(
            state.advance(
                presentation: .finalActionPrompt,
                transitionIdentifier: "transition-a",
                pointer: CGPoint(x: 200, y: 200),
                visibleFrame: visibleFrame,
                now: 400
            ).phase,
            .hidden,
            "The second unanswered opportunity must remain suppressed while the runtime stays pending."
        )
    }

    func testActionsAreAcceptedOnlyForTheCurrentFrozenAttemptBeforeItsDeadline() {
        var state = SelectedDayPlanReminderInteractionState()
        let visibleFrame = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let pointer = CGPoint(x: 700, y: 450)
        _ = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: pointer,
            visibleFrame: visibleFrame,
            now: 0
        )
        _ = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: pointer,
            visibleFrame: visibleFrame,
            now: 1
        )

        XCTAssertTrue(state.acceptsAction(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            now: 12.99
        ))
        XCTAssertFalse(state.acceptsAction(
            presentation: .actionPrompt,
            transitionIdentifier: "stale-transition",
            now: 2
        ))
        XCTAssertFalse(state.acceptsAction(
            presentation: .finalActionPrompt,
            transitionIdentifier: "transition-a",
            now: 2
        ))
        XCTAssertFalse(state.acceptsAction(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            now: 13
        ))
    }

    func testDisplayGeometryChangeResetsStationaryTimer() {
        var state = SelectedDayPlanReminderInteractionState()
        let firstDisplay = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let changedDisplay = CGRect(x: 0, y: 0, width: 1_280, height: 800)
        let pointer = CGPoint(x: 600, y: 400)
        _ = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: pointer,
            visibleFrame: firstDisplay,
            now: 0
        )

        XCTAssertEqual(
            state.advance(
                presentation: .actionPrompt,
                transitionIdentifier: "transition-a",
                pointer: pointer,
                visibleFrame: changedDisplay,
                now: 1
            ).phase,
            .trackingAction,
            "A display/usable-frame change must not freeze against stale geometry."
        )
        XCTAssertEqual(
            state.advance(
                presentation: .actionPrompt,
                transitionIdentifier: "transition-a",
                pointer: pointer,
                visibleFrame: changedDisplay,
                now: 2
            ).phase,
            .frozenAction
        )
    }

    func testExistingPrimaryWindowIsPreferredOverOpeningAnotherOne() {
        let secondary = NSWindow()
        secondary.identifier = .init("purchase")
        let primary = NSWindow()
        primary.identifier = .init("today")

        XCTAssertTrue(
            GentleLoopPrimaryWindowActivation.existingPrimaryWindow(
                in: [secondary, primary]
            ) === primary,
            "The status entry must raise the existing primary window instead of opening another one."
        )
    }

    func testReminderSurfaceHostFillsPanelAndRendersContent() throws {
        let headsUpSize = SelectedDayPlanReminderSurfaceLayout.companionSize(
            for: .headsUp
        )
        let frame = NSRect(origin: .zero, size: headsUpSize)
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        SelectedDayPlanReminderPanelHost.install(
            content: AnyView(ReminderSurfaceView(
                presentation: .headsUp,
                phase: .quickHeadsUp,
                finalReminder: false,
                compact: false,
                action: { _ in }
            )),
            in: panel,
            frame: frame
        )

        let content = try XCTUnwrap(panel.contentView)
        XCTAssertEqual(panel.contentView?.bounds.size, frame.size)
        XCTAssertEqual(content.frame.size, panel.contentView?.bounds.size)
        XCTAssertTrue(
            content.acceptsFirstMouse(for: nil),
            "The frozen reminder must not discard the first deliberate click."
        )
        XCTAssertGreaterThan(
            renderedPanelContent(in: panel),
            40,
            "The visible reminder surface must render title and context, not a blank panel."
        )

        SelectedDayPlanReminderPanelHost.install(
            content: AnyView(ReminderSurfaceView(
                presentation: .actionPrompt,
                phase: .frozenAction,
                finalReminder: false,
                compact: false,
                action: { _ in }
            )),
            in: panel,
            frame: NSRect(
                origin: .zero,
                size: SelectedDayPlanReminderSurfaceLayout.companionSize(
                    for: .actionPrompt
                )
            )
        )
        let updatedContent = try XCTUnwrap(panel.contentView)
        XCTAssertTrue(
            updatedContent === content,
            "Refreshing reminder content must not replace the hit-test view between mouse down and mouse up."
        )
        XCTAssertEqual(
            panel.contentView?.bounds.size,
            SelectedDayPlanReminderSurfaceLayout.companionSize(for: .actionPrompt)
        )
        XCTAssertEqual(updatedContent.frame.size, panel.contentView?.bounds.size)
        XCTAssertGreaterThan(
            renderedPanelContent(in: panel),
            40,
            "An action-prompt update must replace the visible panel host with rendered content."
        )
    }

    func testReminderPanelIsKeyCapableAndAcceptsInputOnlyAfterFreeze() {
        let panel = SelectedDayPlanReminderPanel(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 144),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let nativeRole = panel.accessibilityRole()
        let nativeSubrole = panel.accessibilitySubrole()

        SelectedDayPlanReminderPanelHost.configureInteraction(
            for: .trackingAction,
            in: panel
        )
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.becomesKeyOnlyIfNeeded)
        XCTAssertEqual(panel.accessibilityRole(), nativeRole)
        XCTAssertEqual(panel.accessibilitySubrole(), nativeSubrole)

        SelectedDayPlanReminderPanelHost.configureInteraction(
            for: .frozenAction,
            in: panel
        )
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.becomesKeyOnlyIfNeeded)
        XCTAssertEqual(panel.accessibilityRole(), nativeRole)
        XCTAssertEqual(panel.accessibilitySubrole(), nativeSubrole)
    }

    func testReminderPanelFactoryCreatesANonactivatingKeyboardCapableSurface() {
        let frame = CGRect(x: 120, y: 200, width: 320, height: 144)
        let panel = SelectedDayPlanReminderPanelHost.makePanel(frame: frame)

        XCTAssertTrue(panel is SelectedDayPlanReminderPanel)
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertFalse(panel.isMovable)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertTrue(panel.autorecalculatesKeyViewLoop)
        XCTAssertEqual(panel.level, .floating)
    }

    func testTrackingContentShowsLocalizedTipAndFrozenContentExposesThreeActions() {
        let tracking = ReminderSurfaceContent(
            presentation: .actionPrompt,
            phase: .trackingAction
        )
        XCTAssertEqual(
            tracking.message,
            GentleLoopLocalization.string(
                "reminder.transition.pointer_tip",
                locale: Locale(identifier: "en")
            )
        )
        XCTAssertEqual(
            tracking.message,
            "Keep the pointer still for 1 second to act."
        )
        XCTAssertTrue(tracking.actions.isEmpty)

        let frozen = ReminderSurfaceContent(
            presentation: .actionPrompt,
            phase: .frozenAction
        )
        XCTAssertEqual(
            frozen.actions,
            [.startNext, .skipNext, .continueCurrent]
        )
        XCTAssertEqual(
            frozen.actionLabels,
            ["Start next", "Skip next", "Continue"]
        )

        let headsUp = ReminderSurfaceContent(
            presentation: .headsUp,
            phase: .quickHeadsUp
        )
        XCTAssertTrue(headsUp.actions.isEmpty)
    }

    func testProductionReminderViewUsesPhaseGatedLocalizedContent() {
        let tracking = ReminderSurfaceView(
            presentation: .actionPrompt,
            phase: .trackingAction,
            finalReminder: false,
            compact: false,
            action: { _ in }
        )
        XCTAssertEqual(
            tracking.content.message,
            "Keep the pointer still for 1 second to act."
        )
        XCTAssertTrue(tracking.content.actions.isEmpty)

        let frozen = ReminderSurfaceView(
            presentation: .actionPrompt,
            phase: .frozenAction,
            finalReminder: false,
            compact: false,
            action: { _ in }
        )
        XCTAssertEqual(
            frozen.content.actionLabels,
            ["Start next", "Skip next", "Continue"]
        )
    }

    func testMultiDisplayFramesRemainOnPointerDisplayAndAvoidPointer() throws {
        let left = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let right = CGRect(x: 1_440, y: 0, width: 1_440, height: 900)
        let pointer = CGPoint(x: 2_000, y: 420)
        let companion = SelectedDayPlanReminderSurfaceLayout.companionFrame(
            pointer: pointer,
            visibleFrame: right,
            size: SelectedDayPlanReminderSurfaceLayout.companionSize(for: .headsUp)
        )
        let toast = try XCTUnwrap(
            SelectedDayPlanReminderSurfaceLayout.toastFrame(
                pointer: pointer,
                visibleFrame: right,
                size: SelectedDayPlanReminderSurfaceLayout.toastSize(for: .headsUp)
            )
        )

        XCTAssertNotNil(companion)
        XCTAssertEqual(companion!.minY, pointer.y + 12)
        XCTAssertEqual(companion!.midX, pointer.x)
        XCTAssertTrue(right.insetBy(dx: 18, dy: 18).contains(companion!))
        XCTAssertFalse(left.contains(companion!))
        XCTAssertFalse(companion!.intersects(CGRect(
            x: pointer.x - 12, y: pointer.y - 12, width: 24, height: 24
        )))
        XCTAssertTrue(right.insetBy(dx: 18, dy: 18).contains(toast))

        let actionToast = try XCTUnwrap(
            SelectedDayPlanReminderSurfaceLayout.toastFrame(
                pointer: pointer,
                visibleFrame: right,
                size: SelectedDayPlanReminderSurfaceLayout.toastSize(
                    for: .actionPrompt
                )
            )
        )
        XCTAssertTrue(right.insetBy(dx: 18, dy: 18).contains(actionToast))

        let actionCompanion = SelectedDayPlanReminderSurfaceLayout.companionFrame(
            pointer: pointer,
            visibleFrame: right,
            size: SelectedDayPlanReminderSurfaceLayout.companionSize(
                for: .actionPrompt
            )
        )
        XCTAssertNotNil(actionCompanion)
        XCTAssertTrue(right.insetBy(dx: 18, dy: 18).contains(actionCompanion!))
        XCTAssertFalse(actionCompanion!.intersects(CGRect(
            x: pointer.x - 12, y: pointer.y - 12, width: 24, height: 24
        )))
    }

    func testTinyVisibleFrameRejectsOffscreenToastAndUsesSystemFallback() throws {
        let tinyVisibleFrame = CGRect(x: 0, y: 0, width: 200, height: 100)
        XCTAssertNil(
            SelectedDayPlanReminderSurfaceLayout.toastFrame(
                pointer: CGPoint(x: 100, y: 50),
                visibleFrame: tinyVisibleFrame,
                size: SelectedDayPlanReminderSurfaceLayout.toastSize(
                    for: .headsUp
                )
            ),
            "A toast that cannot fit its display must not count as foreground delivery."
        )

        let root = URL(
            fileURLWithPath: "/private/tmp/gentle-loop-reminder-tiny-display-\(UUID())",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let reminder = try makeReminderCoordinator(root: root)
        try reminder.refresh(at: reminderDate(hour: 13, minute: 55))
        let delivery = ProductionReminderNotificationDelivery()
        let presentation = SelectedDayPlanReminderPresentationCoordinator(
            reminder: reminder,
            notificationFallback: SelectedDayPlanReminderNotificationFallback(
                delivery: delivery
            ),
            pointerContext: {
                SelectedDayPlanReminderPointerContext(
                    pointer: CGPoint(x: 100, y: 50),
                    visibleFrame: tinyVisibleFrame
                )
            },
            monotonicClock: { 0 }
        )
        defer { presentation.stop() }

        presentation.refresh()

        XCTAssertEqual(presentation.interactionSnapshot.phase, .quickHeadsUp)
        XCTAssertNil(presentation.interactionSnapshot.placement)
        XCTAssertEqual(
            delivery.requests.count,
            1,
            "Impossible foreground geometry must use the deduplicated system fallback."
        )
    }

    func testFrozenToastRejectsGeometryThatWouldCoverThePointer() {
        var state = SelectedDayPlanReminderInteractionState()
        let visibleFrame = CGRect(x: 0, y: 0, width: 400, height: 250)
        let pointer = CGPoint(x: 200, y: 125)
        _ = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: pointer,
            visibleFrame: visibleFrame,
            now: 0
        )

        let frozen = state.advance(
            presentation: .actionPrompt,
            transitionIdentifier: "transition-a",
            pointer: pointer,
            visibleFrame: visibleFrame,
            now: 1
        )

        XCTAssertEqual(frozen.phase, .frozenAction)
        XCTAssertNil(
            frozen.placement,
            "If neither companion nor edge toast avoids the pointer, system fallback must replace the clickable foreground card."
        )
    }

    func testCompanionFrameClampsHorizontallyAndFlipsBelowAtDisplayEdges() throws {
        let visibleFrame = CGRect(x: 1_000, y: 100, width: 800, height: 600)
        let pointer = CGPoint(x: 1_002, y: 690)
        let frame = try XCTUnwrap(
            SelectedDayPlanReminderSurfaceLayout.companionFrame(
                pointer: pointer,
                visibleFrame: visibleFrame,
                size: SelectedDayPlanReminderSurfaceLayout.expandedCompanionSize
            )
        )
        let safeVisibleFrame = visibleFrame.insetBy(dx: 18, dy: 18)
        let pointerExclusion = CGRect(
            x: pointer.x - 12,
            y: pointer.y - 12,
            width: 24,
            height: 24
        )

        XCTAssertEqual(frame.minX, safeVisibleFrame.minX)
        XCTAssertEqual(frame.maxY, pointer.y - 12)
        XCTAssertTrue(safeVisibleFrame.contains(frame))
        XCTAssertFalse(frame.intersects(pointerExclusion))
    }

    func testCompanionIsPreferredAndToastIsOnlyTheFallbackSurface() {
        XCTAssertEqual(
            SelectedDayPlanReminderForegroundSurface.preferred(
                companionFrame: CGRect(x: 100, y: 100, width: 360, height: 132)
            ),
            .companion
        )
        XCTAssertEqual(
            SelectedDayPlanReminderForegroundSurface.preferred(
                companionFrame: nil
            ),
            .toast
        )
        XCTAssertEqual(
            SelectedDayPlanReminderForegroundSurface.toast.inactiveSurface,
            .companion,
            "Switching to toast must hide any prior visible companion."
        )
        XCTAssertEqual(
            SelectedDayPlanReminderForegroundSurface.companion.inactiveSurface,
            .toast,
            "A successful companion delivery must hide any prior toast."
        )
    }

    func testForegroundSurfaceLifecycleReplacesCompanionWithToastThenClearsAtIdle() {
        var state = SelectedDayPlanReminderForegroundSurfaceState()
        XCTAssertNil(state.active)

        XCTAssertNil(state.replace(with: .companion))
        XCTAssertEqual(state.active, .companion)

        XCTAssertEqual(
            state.replace(with: .toast),
            .companion,
            "Toast fallback must retire the previously active companion."
        )
        XCTAssertEqual(state.active, .toast)

        XCTAssertEqual(
            state.hideAll(),
            .toast,
            "An idle refresh must retire the active foreground surface."
        )
        XCTAssertNil(state.active)
    }

    func testProductionCoordinatorFreezesThenTimesOutWithoutSystemFallback() throws {
        let root = URL(
            fileURLWithPath: "/private/tmp/gentle-loop-reminder-presentation-\(UUID())",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 12)
        let workday = SelectedDayPlanWorkday(
            isEnabled: true,
            startMinute: 9 * 60,
            endMinute: 20 * 60
        )
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: ReminderPresentationWorkdayProvider(workday: workday)
        )
        _ = try service.save(
            blocks: [
                SelectedDayPlanBlock(
                    id: UUID(),
                    kind: .focus,
                    startMinute: 13 * 60,
                    endMinute: 14 * 60,
                    note: "Write"
                ),
                SelectedDayPlanBlock(
                    id: UUID(),
                    kind: .rest,
                    startMinute: 14 * 60,
                    endMinute: 14 * 60 + 15,
                    note: "Rest"
                ),
            ],
            for: date,
            expectedRevision: 0,
            within: workday
        )
        let reminder = SelectedDayPlanReminderCoordinator(
            planService: service,
            timeZone: TimeZone(identifier: "UTC")!
        )
        try reminder.refresh(at: reminderDate(hour: 14, minute: 0))
        XCTAssertEqual(reminder.presentation, .actionPrompt)

        let delivery = ProductionReminderNotificationDelivery()
        let fallback = SelectedDayPlanReminderNotificationFallback(
            delivery: delivery
        )
        var now: TimeInterval = 0
        var pointer = CGPoint(x: 700, y: 450)
        var pointerContextIsAvailable = true
        var pointerContextReadCount = 0
        let visibleFrame = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let presentation = SelectedDayPlanReminderPresentationCoordinator(
            reminder: reminder,
            notificationFallback: fallback,
            pointerContext: {
                pointerContextReadCount += 1
                guard pointerContextIsAvailable else { return nil }
                return SelectedDayPlanReminderPointerContext(
                    pointer: pointer,
                    visibleFrame: visibleFrame
                )
            },
            monotonicClock: { now }
        )
        defer { presentation.stop() }

        presentation.refresh()
        XCTAssertEqual(presentation.interactionSnapshot.phase, .trackingAction)
        now = 1
        presentation.refresh()
        XCTAssertEqual(presentation.interactionSnapshot.phase, .frozenAction)
        let frozenPlacement = presentation.interactionSnapshot.placement

        pointer = CGPoint(x: 1_100, y: 700)
        now = 2
        presentation.refresh()
        XCTAssertEqual(presentation.interactionSnapshot.placement, frozenPlacement)

        now = 13
        presentation.refresh()
        XCTAssertEqual(presentation.interactionSnapshot.phase, .hidden)

        try reminder.refresh(at: reminderDate(hour: 14, minute: 5))
        XCTAssertEqual(reminder.presentation, .finalActionPrompt)
        pointer = CGPoint(x: 700, y: 450)
        now = 300
        presentation.refresh()
        XCTAssertEqual(presentation.interactionSnapshot.phase, .trackingAction)
        now = 301
        presentation.refresh()
        XCTAssertEqual(presentation.interactionSnapshot.phase, .frozenAction)
        now = 313
        presentation.refresh()
        XCTAssertEqual(presentation.interactionSnapshot.phase, .hidden)

        pointerContextIsAvailable = false
        now = 314
        presentation.refresh()
        XCTAssertTrue(
            delivery.requests.isEmpty,
            "Either intentional no-response timeout must stay suppressed instead of masquerading as foreground-delivery failure."
        )
        XCTAssertEqual(
            pointerContextReadCount,
            8,
            "Each refresh must sample live pointer/display geometry exactly once."
        )
    }

    func testRepeatedForegroundFailureKeepsOneFallbackRequest() throws {
        let root = URL(
            fileURLWithPath: "/private/tmp/gentle-loop-reminder-fallback-\(UUID())",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let reminder = try makeReminderCoordinator(root: root)
        try reminder.refresh(at: reminderDate(hour: 13, minute: 55))
        XCTAssertEqual(reminder.presentation, .headsUp)

        let delivery = ProductionReminderNotificationDelivery()
        let presentation = SelectedDayPlanReminderPresentationCoordinator(
            reminder: reminder,
            notificationFallback: SelectedDayPlanReminderNotificationFallback(
                delivery: delivery
            ),
            pointerContext: {
                SelectedDayPlanReminderPointerContext(
                    pointer: CGPoint(x: 700, y: 450),
                    visibleFrame: CGRect(
                        x: 0,
                        y: 0,
                        width: 1_440,
                        height: 900
                    )
                )
            },
            monotonicClock: { 0 },
            foregroundDeliveryOverride: {
                SelectedDayPlanReminderForegroundDeliveryOutcome(
                    companionDelivered: false,
                    toastDelivered: false
                )
            }
        )
        defer { presentation.stop() }

        presentation.refresh()
        presentation.refresh()

        XCTAssertEqual(
            delivery.requests.count,
            1,
            "Fast foreground retries must retain fallback ownership and deduplicate the same sound notification."
        )
    }

    func testIdleReminderHasNoPresentation() throws {
        let root = URL(
            fileURLWithPath: "/private/tmp/gentle-loop-reminder-idle-\(UUID())",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: ReminderPresentationWorkdayProvider(workday: .init(
                isEnabled: true,
                startMinute: 9 * 60,
                endMinute: 20 * 60
            ))
        )
        let reminder = SelectedDayPlanReminderCoordinator(
            planService: service,
            timeZone: TimeZone(identifier: "UTC")!,
            clock: { Date() }
        )
        try reminder.refresh()
        XCTAssertEqual(reminder.presentation, .none)
    }

    private func renderedNonWhitePixels(in view: NSView) -> Int {
        view.window?.displayIfNeeded()
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            return 0
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        var count = 0
        for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
                    continue
                }
                if color.redComponent < 0.92 || color.greenComponent < 0.92 || color.blueComponent < 0.92 {
                    count += 1
                }
            }
        }
        return count
    }

    private func renderedPanelContent(in panel: NSPanel) -> Int {
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        guard let content = panel.contentView else {
            return 0
        }
        return renderedNonWhitePixels(in: content)
    }

    private func reminderDate(hour: Int, minute: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(
            year: 2026,
            month: 8,
            day: 12,
            hour: hour,
            minute: minute
        ))!
    }

    private func makeReminderCoordinator(
        root: URL
    ) throws -> SelectedDayPlanReminderCoordinator {
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 12)
        let workday = SelectedDayPlanWorkday(
            isEnabled: true,
            startMinute: 9 * 60,
            endMinute: 20 * 60
        )
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: ReminderPresentationWorkdayProvider(workday: workday)
        )
        _ = try service.save(
            blocks: [
                SelectedDayPlanBlock(
                    id: UUID(),
                    kind: .focus,
                    startMinute: 13 * 60,
                    endMinute: 14 * 60,
                    note: "Write"
                ),
                SelectedDayPlanBlock(
                    id: UUID(),
                    kind: .rest,
                    startMinute: 14 * 60,
                    endMinute: 14 * 60 + 15,
                    note: "Rest"
                ),
            ],
            for: date,
            expectedRevision: 0,
            within: workday
        )
        return SelectedDayPlanReminderCoordinator(
            planService: service,
            timeZone: TimeZone(identifier: "UTC")!
        )
    }
}

private struct ReminderPresentationWorkdayProvider: SelectedDayPlanWorkdayProviding {
    let workday: SelectedDayPlanWorkday

    func workday(for date: SelectedDayPlanDate) throws -> SelectedDayPlanWorkday {
        workday
    }
}

private final class ProductionReminderNotificationDelivery:
    SelectedDayPlanReminderNotificationDelivering
{
    private(set) var requests: [UNNotificationRequest] = []

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {}

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {}

    func add(
        _ request: UNNotificationRequest,
        completionHandler: @escaping @Sendable (Error?) -> Void
    ) {
        requests.append(request)
        completionHandler(nil)
    }
}
