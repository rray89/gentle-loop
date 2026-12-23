#if DEBUG
import AppKit
import XCTest

@testable import GentleLoopMacUI

@MainActor
final class ScheduledPromptPresenterTests: XCTestCase {
    // Built-in 1512x982 display with a 33 pt menu bar and bottom Dock.
    private let laptop = ScheduledPromptScreen(
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 70, width: 1512, height: 879)
    )
    // External display to the left and above, with negative x origin.
    private let external = ScheduledPromptScreen(
        frame: CGRect(x: -1920, y: 982, width: 1920, height: 1080),
        visibleFrame: CGRect(x: -1920, y: 982, width: 1920, height: 1055)
    )
    // Display below the primary, negative y origin, Dock on its right.
    private let below = ScheduledPromptScreen(
        frame: CGRect(x: 200, y: -1440, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 200, y: -1440, width: 2480, height: 1415)
    )

    // MARK: - Placement

    func testPointerScreenSelectionAcrossDisplaysWithNegativeOrigins() {
        let screens = [laptop, external, below]
        XCTAssertEqual(
            ScheduledPromptLayout.screen(containing: CGPoint(x: 700, y: 500), in: screens),
            laptop
        )
        XCTAssertEqual(
            ScheduledPromptLayout.screen(containing: CGPoint(x: -100, y: 1500), in: screens),
            external
        )
        XCTAssertEqual(
            ScheduledPromptLayout.screen(containing: CGPoint(x: 1000, y: -700), in: screens),
            below
        )
    }

    func testPointerOnTopOrRightEdgeBelongsToThatDisplay() {
        // NSEvent.mouseLocation can report maxX/maxY exactly.
        XCTAssertEqual(
            ScheduledPromptLayout.screen(
                containing: CGPoint(x: 1512, y: 982), in: [external, laptop]
            ),
            laptop
        )
    }

    func testPointerOnNoDisplayFallsBackToFirstAndNoDisplaysIsNil() {
        XCTAssertEqual(
            ScheduledPromptLayout.screen(
                containing: CGPoint(x: 9000, y: 9000), in: [external, laptop]
            ),
            external
        )
        XCTAssertNil(
            ScheduledPromptLayout.screen(containing: .zero, in: [])
        )
    }

    func testFrameSitsTopCentreBelowMenuBarInsideVisibleFrame() {
        let size = CGSize(width: 360, height: 120)
        let frame = ScheduledPromptLayout.frame(size: size, on: laptop)
        XCTAssertEqual(frame.size, size)
        // Centred under the notch, away from the notification corner.
        XCTAssertEqual(frame.midX, laptop.frame.midX)
        XCTAssertEqual(frame.maxY, laptop.visibleFrame.maxY - 10)
        // Below the menu bar, not merely below the display top.
        XCTAssertLessThan(frame.maxY, laptop.frame.maxY - 33)
        XCTAssertTrue(laptop.visibleFrame.contains(frame))
    }

    func testFrameOnNegativeOriginDisplays() {
        let size = CGSize(width: 360, height: 80)
        let left = ScheduledPromptLayout.frame(size: size, on: external)
        XCTAssertEqual(left, CGRect(x: -960 - 180, y: 2037 - 10 - 80, width: 360, height: 80))
        let lower = ScheduledPromptLayout.frame(size: size, on: below)
        // Centred on the display itself, not on the Dock-narrowed visible frame.
        XCTAssertEqual(lower.midX, 200 + 1280)
        XCTAssertEqual(lower.maxY, -25 - 10)
        XCTAssertTrue(below.visibleFrame.contains(lower))
    }

    func testOversizedCardIsClampedIntoTinyVisibleFrame() {
        let tiny = ScheduledPromptScreen(
            frame: CGRect(x: 0, y: 0, width: 300, height: 100),
            visibleFrame: CGRect(x: 0, y: 0, width: 300, height: 80)
        )
        let frame = ScheduledPromptLayout.frame(
            size: CGSize(width: 360, height: 120), on: tiny
        )
        XCTAssertTrue(tiny.visibleFrame.contains(frame))
        XCTAssertEqual(frame.width, 268)
        XCTAssertEqual(frame.height, 60)
    }

    // MARK: - Content

    func testTitlesFollowKindAndBlock() {
        XCTAssertEqual(ScheduledPromptContent.title(kind: .askToStart, blockKind: .rest), "Time to rest")
        XCTAssertEqual(ScheduledPromptContent.title(kind: .askToStart, blockKind: .focus), "Time to focus")
        XCTAssertEqual(ScheduledPromptContent.title(kind: .headsUp, blockKind: .rest), "Rest starts soon")
        XCTAssertEqual(ScheduledPromptContent.title(kind: .headsUp, blockKind: .focus), "Focus starts soon")
    }

    func testSubtitleUsesInjectedTimeZoneAndLocale() throws {
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-07T14:00:00Z"))
        let end = start.addingTimeInterval(600)
        let london = ScheduledPromptContent.scheduled(
            id: "a", kind: .askToStart, blockKind: .rest,
            start: start, end: end,
            timeZone: try XCTUnwrap(TimeZone(identifier: "Europe/London")),
            locale: Locale(identifier: "en_GB")
        )
        XCTAssertEqual(london.title, "Time to rest")
        XCTAssertEqual(london.subtitle, "Rest · 14:00–14:10")

        let tokyo = ScheduledPromptContent.scheduled(
            id: "a", kind: .headsUp, blockKind: .focus,
            start: start, end: end,
            timeZone: try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo")),
            locale: Locale(identifier: "en_GB")
        )
        XCTAssertEqual(tokyo.subtitle, "Focus · 23:00–23:10")

        let vancouver = ScheduledPromptContent.scheduled(
            id: "a", kind: .askToStart, blockKind: .focus,
            start: start, end: end,
            timeZone: try XCTUnwrap(TimeZone(identifier: "America/Vancouver")),
            locale: Locale(identifier: "en_US")
        )
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.timeZone = TimeZone(identifier: "America/Vancouver")
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        XCTAssertEqual(
            vancouver.subtitle,
            "Focus · \(formatter.string(from: start))–\(formatter.string(from: end))"
        )
        XCTAssertTrue(vancouver.subtitle.contains("6:00"))
    }

    func testActionLabelsAndPresence() {
        let ask = ScheduledPromptContent(
            id: "a", kind: .askToStart, blockKind: .rest, title: "t", subtitle: "s"
        )
        XCTAssertTrue(ask.hasActions)
        XCTAssertEqual(ask.startLabel, "Start")
        XCTAssertEqual(ask.skipLabel, "Skip")
        XCTAssertEqual(ask.startAccessibilityLabel, "Start Rest")
        XCTAssertEqual(ask.skipAccessibilityLabel, "Skip Rest")
        let headsUp = ScheduledPromptContent(
            id: "b", kind: .headsUp, blockKind: .focus, title: "t", subtitle: "s"
        )
        XCTAssertFalse(headsUp.hasActions)
    }

    // MARK: - Lifecycle

    func testShowPlacesOnPointerScreenAndOrdersFrontWithoutActivating() throws {
        let harness = Harness(screens: [laptop, external], pointer: CGPoint(x: -500, y: 1500))
        XCTAssertTrue(harness.presenter.show(prompt("rest-1")))
        let panel = try XCTUnwrap(harness.panels.first)
        XCTAssertEqual(harness.panels.count, 1)
        XCTAssertEqual(panel.orderFrontCount, 1)
        XCTAssertEqual(panel.installed.last?.id, "rest-1")
        XCTAssertEqual(
            panel.placedFrames.last,
            ScheduledPromptLayout.frame(size: panel.size, on: external)
        )
        XCTAssertEqual(harness.presenter.visiblePromptID, "rest-1")
        XCTAssertEqual(harness.presenter.visibleScreen, external)
    }

    func testReshowingSameIDUpdatesInPlaceOnItsScreen() throws {
        let harness = Harness(screens: [laptop, external], pointer: CGPoint(x: 100, y: 100))
        XCTAssertTrue(harness.presenter.show(prompt("rest-1", title: "Time to rest")))
        harness.pointer = CGPoint(x: -500, y: 1500)
        XCTAssertTrue(harness.presenter.show(prompt("rest-1", title: "Updated")))
        let panel = try XCTUnwrap(harness.panels.first)
        XCTAssertEqual(harness.panels.count, 1, "One panel is reused")
        XCTAssertEqual(panel.installed.last?.title, "Updated")
        XCTAssertEqual(harness.presenter.visibleScreen, laptop, "Update stays in place")
        XCTAssertEqual(panel.orderOutCount, 0, "Update never flickers the panel out")
    }

    func testUpdateRequiresTheVisibleID() throws {
        let harness = Harness(screens: [laptop], pointer: CGPoint(x: 100, y: 100))
        XCTAssertFalse(harness.presenter.update(prompt("missing")))
        XCTAssertTrue(harness.panels.isEmpty)
        harness.presenter.show(prompt("rest-1"))
        XCTAssertFalse(harness.presenter.update(prompt("other")))
        XCTAssertEqual(harness.presenter.visiblePromptID, "rest-1")
        XCTAssertTrue(harness.presenter.update(prompt("rest-1", title: "New")))
        XCTAssertEqual(harness.panels.first?.installed.last?.title, "New")
    }

    func testNewIDReplacesOldOnCurrentPointerScreenAndDisarmsOldActions() throws {
        var started: [String] = []
        let harness = Harness(screens: [laptop, external], pointer: CGPoint(x: 100, y: 100))
        harness.presenter.show(prompt("rest-1", onStart: { started.append("rest-1") }))
        let panel = try XCTUnwrap(harness.panels.first)
        let oldInstalled = try XCTUnwrap(panel.installed.last)
        harness.pointer = CGPoint(x: -500, y: 1500)
        XCTAssertTrue(harness.presenter.show(prompt("focus-2", block: .focus, onStart: {
            started.append("focus-2")
        })))
        XCTAssertEqual(harness.presenter.visiblePromptID, "focus-2")
        XCTAssertEqual(harness.presenter.visibleScreen, external)
        oldInstalled.onStart()
        XCTAssertEqual(started, [], "A replaced prompt's button does nothing")
        XCTAssertEqual(harness.presenter.visiblePromptID, "focus-2")
        try XCTUnwrap(panel.installed.last).onStart()
        XCTAssertEqual(started, ["focus-2"])
    }

    func testDismissOnlyMatchingID() throws {
        let harness = Harness(screens: [laptop], pointer: CGPoint(x: 100, y: 100))
        harness.presenter.show(prompt("rest-1"))
        let panel = try XCTUnwrap(harness.panels.first)
        harness.presenter.dismiss(id: "other")
        XCTAssertEqual(harness.presenter.visiblePromptID, "rest-1")
        XCTAssertEqual(panel.orderOutCount, 0)
        harness.presenter.dismiss(id: "rest-1")
        XCTAssertNil(harness.presenter.visiblePromptID)
        XCTAssertEqual(panel.orderOutCount, 1)
        XCTAssertFalse(panel.isShown)
    }

    func testStartHidesFirstAndFiresOnce() throws {
        var events: [String] = []
        let harness = Harness(screens: [laptop], pointer: CGPoint(x: 100, y: 100))
        harness.presenter.show(prompt(
            "rest-1",
            onStart: { events.append("start") },
            onSkip: { events.append("skip") }
        ))
        let panel = try XCTUnwrap(harness.panels.first)
        let installed = try XCTUnwrap(panel.installed.last)
        installed.onStart()
        XCTAssertEqual(events, ["start"])
        XCTAssertFalse(panel.isShown)
        XCTAssertNil(harness.presenter.visiblePromptID)
        installed.onStart()
        installed.onSkip()
        XCTAssertEqual(events, ["start"], "Only the first click counts")
    }

    /// The card once stayed up 2-3 s after a click while the
    /// answer was recorded. A click takes the card off the screen at once,
    /// with no fade, and the caller hears of it only after that turn.
    func testClickHidesTheCardBeforeTheCallerRecordsIt() throws {
        for button in ["start", "skip", "start-on-screen"] {
            var events: [String] = []
            let harness = Harness(screens: [laptop], pointer: CGPoint(x: 100, y: 100))
            harness.holdClicks = true
            harness.presenter.show(prompt(
                "rest-1",
                onStart: { events.append("start") },
                onSkip: { events.append("skip") },
                onStartOnScreen: { events.append("start-on-screen") }
            ))
            let panel = try XCTUnwrap(harness.panels.first)
            let installed = try XCTUnwrap(panel.installed.last)
            switch button {
            case "start": installed.onStart()
            case "skip": installed.onSkip()
            default: installed.onStartOnScreen()
            }
            XCTAssertFalse(panel.isShown, button)
            XCTAssertEqual(panel.immediateOrderOutCount, 1, "\(button) hides with no closing animation")
            XCTAssertNil(harness.presenter.visiblePromptID)
            XCTAssertEqual(events, [], "\(button) is not recorded inside the click")
            installed.onStart()
            installed.onSkip()
            harness.finishHiding()
            XCTAssertEqual(events, [button], "Only the first click counts")
        }
    }

    /// The production panel installs a wrapped copy of the content: Start
    /// On-Screen Rest must reach the caller through it, like Start and Skip.
    func testStartOnScreenHidesFirstAndFiresOnce() throws {
        var events: [String] = []
        let harness = Harness(screens: [laptop], pointer: CGPoint(x: 100, y: 100))
        harness.presenter.show(prompt(
            "rest-1",
            onStart: { events.append("start") },
            onSkip: { events.append("skip") },
            onStartOnScreen: { events.append("start-on-screen") }
        ))
        let panel = try XCTUnwrap(harness.panels.first)
        let installed = try XCTUnwrap(panel.installed.last)
        XCTAssertTrue(installed.offersOnScreenStart)
        installed.onStartOnScreen()
        XCTAssertEqual(events, ["start-on-screen"])
        XCTAssertFalse(panel.isShown)
        XCTAssertNil(harness.presenter.visiblePromptID)
        installed.onStartOnScreen()
        installed.onStart()
        XCTAssertEqual(events, ["start-on-screen"], "Only the first click counts")
    }

    func testSkipHidesAndFiresOnce() throws {
        var events: [String] = []
        let harness = Harness(screens: [laptop], pointer: CGPoint(x: 100, y: 100))
        harness.presenter.show(prompt(
            "rest-1",
            onStart: { events.append("start") },
            onSkip: { events.append("skip") }
        ))
        let installed = try XCTUnwrap(harness.panels.first?.installed.last)
        installed.onSkip()
        installed.onSkip()
        XCTAssertEqual(events, ["skip"])
        XCTAssertNil(harness.presenter.visiblePromptID)
    }

    func testHeadsUpCarriesNoActions() throws {
        var events: [String] = []
        let harness = Harness(screens: [laptop], pointer: CGPoint(x: 100, y: 100))
        harness.presenter.show(prompt(
            "rest-1", kind: .headsUp, onStart: { events.append("start") }
        ))
        try XCTUnwrap(harness.panels.first?.installed.last).onStart()
        XCTAssertEqual(events, [])
        XCTAssertEqual(harness.presenter.visiblePromptID, "rest-1")
    }

    func testHeadsUpHidesItselfAfterFiveSecondsButAskDoesNot() throws {
        let harness = Harness(screens: [laptop], pointer: CGPoint(x: 100, y: 100))
        harness.presenter.show(prompt("heads-1", kind: .headsUp))
        XCTAssertEqual(harness.delays, [5])
        harness.fireTimers()
        XCTAssertNil(harness.presenter.visiblePromptID)
        XCTAssertFalse(try XCTUnwrap(harness.panels.first).isShown)

        harness.presenter.show(prompt("ask-1"))
        XCTAssertEqual(harness.delays, [5], "Ask First has no timeout")
        harness.fireTimers()
        XCTAssertEqual(harness.presenter.visiblePromptID, "ask-1")
    }

    func testStaleHeadsUpTimerDoesNotHideALaterPrompt() throws {
        let harness = Harness(screens: [laptop], pointer: CGPoint(x: 100, y: 100))
        harness.presenter.show(prompt("heads-1", kind: .headsUp))
        harness.presenter.show(prompt("ask-1"))
        harness.fireTimers()
        XCTAssertEqual(harness.presenter.visiblePromptID, "ask-1")
        // Updating a heads-up in place does not restart its five seconds.
        harness.presenter.show(prompt("heads-2", kind: .headsUp))
        harness.presenter.show(prompt("heads-2", kind: .headsUp))
        XCTAssertEqual(harness.delays, [5, 5])
    }

    func testCloseHidesAnyPromptAndReportsOnceWithoutStartOrSkip() throws {
        var events: [String] = []
        let harness = Harness(screens: [laptop], pointer: CGPoint(x: 100, y: 100))
        harness.presenter.show(prompt(
            "ask-1",
            onStart: { events.append("start") },
            onSkip: { events.append("skip") },
            onClose: { events.append("close") }
        ))
        let ask = try XCTUnwrap(harness.panels.first?.installed.last)
        ask.onClose()
        ask.onClose()
        ask.onStart()
        XCTAssertEqual(events, ["close"])
        XCTAssertNil(harness.presenter.visiblePromptID)

        harness.presenter.show(prompt(
            "heads-1", kind: .headsUp, onClose: { events.append("closed heads-up") }
        ))
        try XCTUnwrap(harness.panels.first?.installed.last).onClose()
        XCTAssertEqual(events, ["close", "closed heads-up"])
        XCTAssertNil(harness.presenter.visiblePromptID)

        // A closed Ask can be shown again (its later reminder).
        harness.presenter.show(prompt("ask-1"))
        XCTAssertEqual(harness.presenter.visiblePromptID, "ask-1")
    }

    func testNoScreensReturnsNotDeliveredAndClearsOldPrompt() {
        let harness = Harness(screens: [laptop], pointer: CGPoint(x: 100, y: 100))
        harness.presenter.show(prompt("rest-1"))
        harness.screens = []
        XCTAssertFalse(harness.presenter.show(prompt("focus-2")))
        XCTAssertNil(harness.presenter.visiblePromptID)
        XCTAssertFalse(harness.panels[0].isShown)
    }

    func testPanelThatCannotOrderFrontIsNotDelivered() {
        let harness = Harness(screens: [laptop], pointer: CGPoint(x: 100, y: 100))
        harness.orderFrontSucceeds = false
        XCTAssertFalse(harness.presenter.show(prompt("rest-1")))
        XCTAssertNil(harness.presenter.visiblePromptID)
    }

    // MARK: - Display reconfiguration

    func testRemovedDisplayMovesPromptToPointerScreen() throws {
        let harness = Harness(screens: [laptop, external], pointer: CGPoint(x: -500, y: 1500))
        harness.presenter.show(prompt("rest-1"))
        XCTAssertEqual(harness.presenter.visibleScreen, external)
        harness.screens = [laptop]
        harness.pointer = CGPoint(x: 600, y: 600)
        harness.postScreenChange()
        XCTAssertEqual(harness.presenter.visibleScreen, laptop)
        XCTAssertEqual(
            harness.presenter.visibleFrame,
            ScheduledPromptLayout.frame(size: harness.panels[0].size, on: laptop)
        )
        XCTAssertTrue(harness.panels[0].isShown)
        XCTAssertEqual(harness.presenter.visiblePromptID, "rest-1")
    }

    func testSurvivingDisplayKeepsPromptWithRefreshedVisibleFrame() throws {
        let harness = Harness(screens: [laptop, external], pointer: CGPoint(x: 100, y: 100))
        harness.presenter.show(prompt("rest-1"))
        let resized = ScheduledPromptScreen(
            frame: laptop.frame,
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 949)
        )
        harness.screens = [external, resized]
        harness.pointer = CGPoint(x: -500, y: 1500)
        harness.postScreenChange()
        XCTAssertEqual(harness.presenter.visibleScreen, resized)
        XCTAssertEqual(harness.presenter.visibleFrame?.midX, 756)
        XCTAssertEqual(harness.presenter.visibleFrame?.maxY, 949 - 10)
    }

    func testAllDisplaysGoneHidesThenReturningDisplayShowsAgain() throws {
        var started = 0
        let harness = Harness(screens: [laptop], pointer: CGPoint(x: 100, y: 100))
        harness.presenter.show(prompt("rest-1", onStart: { started += 1 }))
        harness.screens = []
        harness.postScreenChange()
        XCTAssertFalse(harness.panels[0].isShown)
        XCTAssertEqual(harness.presenter.visiblePromptID, "rest-1")
        try XCTUnwrap(harness.panels[0].installed.last).onStart()
        XCTAssertEqual(started, 0, "A hidden prompt cannot be actioned")
        harness.screens = [laptop]
        harness.postScreenChange()
        XCTAssertTrue(harness.panels[0].isShown)
        try XCTUnwrap(harness.panels[0].installed.last).onStart()
        XCTAssertEqual(started, 1)
    }

    func testScreenChangeWithoutPromptDoesNothing() {
        let harness = Harness(screens: [laptop], pointer: .zero)
        harness.postScreenChange()
        XCTAssertTrue(harness.panels.isEmpty)
    }

    // MARK: - Production panel flags (never ordered on screen)

    func testProductionPanelIsNonActivatingFloatingOnAllSpaces() throws {
        let panel = ScheduledPromptPanel()
        defer { panel.close() }
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.styleMask.contains(.titled))
        XCTAssertEqual(panel.level, .statusBar)
        XCTAssertGreaterThan(panel.level.rawValue, NSWindow.Level.floating.rawValue)
        let behavior = panel.collectionBehavior
        XCTAssertTrue(behavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(behavior.contains(.fullScreenAuxiliary))
        XCTAssertTrue(behavior.contains(.stationary))
        XCTAssertTrue(behavior.contains(.ignoresCycle))
        XCTAssertFalse(behavior.contains(.moveToActiveSpace))
        XCTAssertFalse(behavior.contains(.managed))
        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.canBecomeKey, "Key only after a deliberate click")
        XCTAssertFalse(panel.becomesKeyOnlyIfNeeded)
        XCTAssertFalse(panel.isOpaque)
        XCTAssertTrue(panel.hasShadow)
        XCTAssertFalse(panel.isMovable)
        XCTAssertFalse(panel.isReleasedWhenClosed)
        XCTAssertFalse(panel.isVisible)
        XCTAssertFalse(panel.isKeyWindow)
        XCTAssertTrue(panel.installedHostingView.acceptsFirstMouse(for: nil))
    }

    func testProductionPanelInstallsCardAndReportsFittingSize() throws {
        let panel = ScheduledPromptPanel()
        defer { panel.close() }
        let ask = panel.install(prompt("a"))
        let headsUp = panel.install(prompt("b", kind: .headsUp))
        let focusAsk = panel.install(prompt("c", block: .focus))
        // A Rest's Ask has three buttons and the wider card; the others keep the standard width.
        XCTAssertEqual(ask.width, ScheduledPromptLayout.threeButtonCardWidth)
        XCTAssertEqual(headsUp.width, ScheduledPromptLayout.cardWidth)
        XCTAssertEqual(focusAsk.width, ScheduledPromptLayout.cardWidth)
        XCTAssertGreaterThan(headsUp.height, 40)
        XCTAssertGreaterThan(ask.height, headsUp.height, "Buttons add a row")
        panel.place(at: CGRect(x: 10, y: 20, width: ask.width, height: ask.height))
        XCTAssertEqual(panel.frame.size, ask)
        XCTAssertFalse(panel.isVisible, "Placing never orders the panel in")
    }

    func testLivePresenterWithoutScreensIsNotDeliveredAndCreatesNoWindow() {
        let before = NSApplication.shared.windows.count
        let presenter = ScheduledPromptPanelPresenter(
            pointerLocation: { .zero }, screens: { [] }
        )
        XCTAssertFalse(presenter.show(prompt("rest-1")))
        XCTAssertNil(presenter.visiblePromptID)
        XCTAssertEqual(NSApplication.shared.windows.count, before)
    }

    // MARK: - Helpers

    private func prompt(
        _ id: String,
        kind: ScheduledPromptKind = .askToStart,
        block: ScheduledPromptBlockKind = .rest,
        title: String? = nil,
        onStart: @escaping @MainActor () -> Void = {},
        onSkip: @escaping @MainActor () -> Void = {},
        onStartOnScreen: @escaping @MainActor () -> Void = {},
        onClose: @escaping @MainActor () -> Void = {}
    ) -> ScheduledPromptContent {
        ScheduledPromptContent(
            id: id,
            kind: kind,
            blockKind: block,
            title: title ?? ScheduledPromptContent.title(kind: kind, blockKind: block),
            subtitle: "Rest · 14:00–14:10",
            onStart: onStart,
            onSkip: onSkip,
            onStartOnScreen: onStartOnScreen,
            onClose: onClose
        )
    }
}

@MainActor
private final class FakePanel: ScheduledPromptPanelHosting {
    let size: CGSize
    var orderFrontSucceeds: () -> Bool
    var installed: [ScheduledPromptContent] = []
    var placedFrames: [CGRect] = []
    var orderFrontCount = 0
    var orderOutCount = 0
    var isShown = false

    init(size: CGSize, orderFrontSucceeds: @escaping () -> Bool) {
        self.size = size
        self.orderFrontSucceeds = orderFrontSucceeds
    }

    func install(_ content: ScheduledPromptContent) -> CGSize {
        installed.append(content)
        return size
    }

    func place(at frame: CGRect) { placedFrames.append(frame) }

    func orderFrontWithoutActivating() -> Bool {
        orderFrontCount += 1
        isShown = orderFrontSucceeds()
        return isShown
    }

    func orderOut() {
        orderOutCount += 1
        isShown = false
    }

    var immediateOrderOutCount = 0
    func orderOutImmediately() {
        immediateOrderOutCount += 1
        orderOut()
    }
}

@MainActor
private final class Harness {
    var screens: [ScheduledPromptScreen]
    var pointer: CGPoint
    var orderFrontSucceeds = true
    var panels: [FakePanel] = []
    let center = NotificationCenter()
    private(set) var delays: [TimeInterval] = []
    private var timers: [@MainActor () -> Void] = []
    /// When true, a click's action waits in `afterHiding` until
    /// `finishHiding()`, as it waits one display frame in production.
    var holdClicks = false
    private(set) var heldClicks: [@MainActor () -> Void] = []
    private(set) var presenter: ScheduledPromptPanelPresenter!

    init(screens: [ScheduledPromptScreen], pointer: CGPoint) {
        self.screens = screens
        self.pointer = pointer
        presenter = ScheduledPromptPanelPresenter(
            pointerLocation: { [unowned self] in self.pointer },
            screens: { [unowned self] in self.screens },
            makePanel: { [unowned self] in
                let panel = FakePanel(
                    size: CGSize(width: 360, height: 112),
                    orderFrontSucceeds: { [unowned self] in self.orderFrontSucceeds }
                )
                self.panels.append(panel)
                return panel
            },
            notificationCenter: center,
            runAfter: { [unowned self] delay, action in
                self.delays.append(delay)
                self.timers.append(action)
            },
            afterHiding: { [unowned self] action in
                if self.holdClicks { self.heldClicks.append(action) } else { action() }
            }
        )
    }

    func finishHiding() {
        let due = heldClicks
        heldClicks = []
        due.forEach { $0() }
    }

    func fireTimers() {
        let due = timers
        timers = []
        due.forEach { $0() }
    }

    func postScreenChange() {
        // Posted on the main thread, as AppKit does; handled synchronously.
        center.post(
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }
}
#endif
