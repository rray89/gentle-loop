#if DEBUG
import AppKit
import CoreGraphics
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

/// Records each display's surface as the real coordinator assigns it.
@MainActor final class SurfaceRecordingWindow: BreakPresentationWindowManaging {
    let displayID: UInt32
    let content: ScheduledRestWindowContent
    private(set) var surface: ScheduledRestDisplaySurface?
    private(set) var isOpen = true

    init(display: BreakPresentationDisplay, content: ScheduledRestWindowContent) {
        displayID = display.id
        self.content = content
    }

    func update(frame: CGRect, isControlDisplay: Bool) {
        surface = content.surface(isControlDisplay: isControlDisplay)
    }
    func orderFront(makeKey: Bool) {}
    func relinquishControl() { surface = .cover }
    func closeAndRelease() { isOpen = false }
}

@MainActor final class SilentFocusManager: BreakPresentationFocusManaging {
    var activations = 0
    var restores = 0
    func capturePriorApplication() {}
    func activatePresentation() { activations += 1 }
    func restorePriorApplicationIfAppropriate() { restores += 1 }
}

/// A detector whose answer can change, counting how often it is asked.
@MainActor final class ScriptedFullScreenDetector: FullScreenAppDetecting {
    var observation: FullScreenAppObservation
    private(set) var observations = 0
    init(_ observation: FullScreenAppObservation) { self.observation = observation }
    func observe() -> FullScreenAppObservation {
        observations += 1
        return observation
    }
}

@MainActor
@Suite("Scheduled Rest displays, full-screen apps and the menu bar switch", .serialized)
struct ScheduledRestDisplaysTests {
    // MARK: Full-screen detector heuristic

    /// Display 1 is primary (with the menu bar), display 2 sits to its right.
    private let main = FullScreenDisplaySample(id: 1, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900))
    private let side = FullScreenDisplaySample(id: 2, bounds: CGRect(x: 1440, y: 0, width: 1920, height: 1080))
    private let ownPID: Int32 = 42
    private var menuBar: FullScreenWindowSample {
        .init(ownerPID: 1, ownerName: "Window Server", layer: FullScreenAppHeuristic.menuBarLayer,
              bounds: CGRect(x: 0, y: 0, width: 1440, height: 24))
    }

    private func app(_ bounds: CGRect, pid: Int32 = 500, owner: String = "Video", layer: Int = 0,
                     alpha: Double = 1) -> FullScreenWindowSample {
        .init(ownerPID: pid, ownerName: owner, layer: layer, bounds: bounds, alpha: alpha)
    }

    private func detect(_ windows: [FullScreenWindowSample],
                        displays: [FullScreenDisplaySample]? = nil) -> [UInt32] {
        FullScreenAppHeuristic.fullScreenDisplayIDs(displays: displays ?? [main, side], windows: windows, ownPID: ownPID)
    }

    @Test("A full-screen app on a secondary display is detected there only")
    func fullScreenOnSecondary() {
        #expect(detect([menuBar, app(side.bounds)]) == [2])
    }

    @Test("A zoomed window below a visible menu bar is not full screen")
    func ordinaryMaximizedWindow() {
        let zoomed = app(CGRect(x: 0, y: 24, width: 1440, height: 876))
        #expect(detect([menuBar, zoomed]).isEmpty)
        // A zoomed window on an external display with its own menu bar
        // (separate Spaces) stays below that menu bar.
        let sideMenuBar = FullScreenWindowSample(ownerPID: 1, ownerName: "Window Server",
            layer: FullScreenAppHeuristic.menuBarLayer, bounds: CGRect(x: 1440, y: 0, width: 1920, height: 24))
        #expect(detect([menuBar, sideMenuBar, app(CGRect(x: 1440, y: 24, width: 1920, height: 1056))]).isEmpty)
        // Narrower than the display: not counted even with no menu bar.
        #expect(detect([app(CGRect(x: 1440, y: 0, width: 1200, height: 1080))]).isEmpty)
    }

    @Test("Gentle Loop's own windows, the desktop, Finder and system surfaces never count")
    func exclusions() {
        #expect(detect([app(side.bounds, pid: ownPID, owner: "Gentle Loop")]).isEmpty)
        #expect(detect([app(side.bounds, owner: "Finder")]).isEmpty)
        #expect(detect([app(side.bounds, owner: "Dock", layer: 20)]).isEmpty)
        #expect(detect([app(side.bounds, owner: "Finder", layer: Int(CGWindowLevelForKey(.desktopIconWindow)))]).isEmpty)
        #expect(detect([app(side.bounds, owner: "WindowManager")]).isEmpty)
        // A floating panel drawn above ordinary windows is not an app's full screen.
        #expect(detect([app(side.bounds, layer: 3)]).isEmpty)
        // Invisible or off-screen windows do not count.
        #expect(detect([app(side.bounds, alpha: 0)]).isEmpty)
        var hidden = app(side.bounds)
        hidden.isOnScreen = false
        #expect(detect([hidden]).isEmpty)
    }

    @Test("A full-screen app whose menu bar is showing still counts: pointer at the top edge, any display")
    func fullScreenWithMenuBarShown() {
        // The menu bar slides in over a native full-screen window, which keeps
        // the whole display frame. A titled window never reaches the top edge
        // under a visible menu bar.
        #expect(detect([menuBar, app(main.bounds)]) == [1])
        let sideMenuBar = FullScreenWindowSample(ownerPID: 1, ownerName: "Window Server",
            layer: FullScreenAppHeuristic.menuBarLayer, bounds: CGRect(x: 1440, y: 0, width: 1920, height: 24))
        #expect(detect([menuBar, sideMenuBar, app(side.bounds)]) == [2])
        // Own windows and system surfaces still never count.
        #expect(detect([menuBar, sideMenuBar, app(side.bounds, pid: ownPID)]).isEmpty)
        #expect(detect([menuBar, sideMenuBar, app(side.bounds, owner: "Finder")]).isEmpty)
    }

    @Test("A full-screen app below a camera housing counts; with the menu bar shown it does not")
    func notchedDisplay() {
        let notched = FullScreenDisplaySample(id: 3, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), topInset: 32)
        let belowNotch = app(CGRect(x: 0, y: 32, width: 1512, height: 950))
        #expect(detect([belowNotch], displays: [notched]) == [3])
        let notchedMenuBar = FullScreenWindowSample(ownerPID: 1, ownerName: "Window Server",
            layer: FullScreenAppHeuristic.menuBarLayer, bounds: CGRect(x: 0, y: 0, width: 1512, height: 32))
        #expect(detect([notchedMenuBar, belowNotch], displays: [notched]).isEmpty)
        // Without a safe-area inset the same window is too short.
        let plain = FullScreenDisplaySample(id: 3, bounds: notched.bounds)
        #expect(detect([belowNotch], displays: [plain]).isEmpty)
    }

    @Test("The system adapter reads only owner, layer, bounds, alpha and on-screen state")
    func systemSampleParsing() throws {
        let info: [String: Any] = [
            kCGWindowOwnerPID as String: NSNumber(value: 77),
            kCGWindowOwnerName as String: "Video",
            kCGWindowLayer as String: NSNumber(value: 0),
            kCGWindowBounds as String: CGRect(x: 1440, y: 0, width: 1920, height: 1080).dictionaryRepresentation,
            kCGWindowAlpha as String: NSNumber(value: 1.0),
            kCGWindowIsOnscreen as String: NSNumber(value: true),
        ]
        let sample = try #require(SystemFullScreenAppDetector.sample(info))
        #expect(sample == FullScreenWindowSample(ownerPID: 77, ownerName: "Video", layer: 0,
                                                 bounds: CGRect(x: 1440, y: 0, width: 1920, height: 1080)))
        #expect(SystemFullScreenAppDetector.sample([kCGWindowOwnerPID as String: NSNumber(value: 1)]) == nil)
    }

    // MARK: Executor rig

    private static let primary = BreakPresentationDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), isPrimary: true)
    private static let right = BreakPresentationDisplay(id: 2, frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080), isPrimary: false)
    private static let left = BreakPresentationDisplay(id: 3, frame: CGRect(x: -1280, y: 0, width: 1280, height: 800), isPrimary: false)

    private func block(_ kind: SelectedDayPlanBlockKind, _ start: Int, _ end: Int) -> SelectedDayPlanBlock {
        .init(id: UUID(), kind: kind, startMinute: start, endMinute: end, note: "")
    }

    /// A Rest from 10:00 to 10:15 between two Focus blocks, Auto Start.
    private func startedHarness(screen: @escaping @MainActor (M3NativeAskProducer, TimeZone) -> M3ScheduledRestScreen)
        async throws -> ExecutorHarness {
        let h = try ExecutorHarness()
        try await h.setUp([block(.focus, 540, 600), block(.rest, 600, 615), block(.focus, 615, 660)], mode: .automatic)
        try await h.advance(toMinute: 530)
        let monitor = SystemDeadlinePresenceMonitor(workspaceCenter: NotificationCenter(),
            distributedCenter: NotificationCenter(), systemCenter: NotificationCenter(),
            queryScreenLockState: { false }, readClock: { [clock = h.clock] in clock.read() })
        h.runner = ScheduledPlanExecutor(store: h.store, scope: h.scope, executor: h.admission,
            clock: { [clock = h.clock] in clock.read() }, presence: monitor, scheduler: h.scheduler,
            presenter: h.presenter, makeScreen: { producer, zone, _ in screen(producer, zone) })
        h.runner.start()
        try #require(h.runner.phaseForTesting == .running)
        return h
    }

    private final class Box<Value> { var value: Value?; init() {} }

    // MARK: Display surfaces

    @Test("All displays: the pointer's display gets the full Rest, every other display a cover")
    func pointerDisplayGetsFullContent() async throws {
        let windows = Box<[SurfaceRecordingWindow]>()
        windows.value = []
        let focus = SilentFocusManager()
        let h = try await startedHarness { producer, zone in
            M3ScheduledRestScreen(producer: producer, timeZone: zone, displaySelection: .allDisplays,
                fullScreen: FixedFullScreenAppDetector.never,
                displays: { [Self.primary, Self.right, Self.left] },
                selectionEvidence: { .init(pointerLocation: CGPoint(x: 1_600, y: 500), frontmostWindowDisplayID: nil) },
                makeWindow: { display, content in
                    let window = SurfaceRecordingWindow(display: display, content: content)
                    windows.value?.append(window)
                    return window
                },
                focusManager: focus)
        }
        try await h.advance(toMinute: 601)
        let opened = try #require(windows.value)
        #expect(Set(opened.map(\.displayID)) == [1, 2, 3])
        #expect(opened.filter { $0.surface == .fullContent }.map(\.displayID) == [2])
        #expect(opened.filter { $0.surface == .cover }.count == 2)
        #expect(focus.activations == 1)
        // The Rest ends: every window closes.
        try await h.advance(toMinute: 616)
        #expect(opened.allSatisfy { !$0.isOpen })
        await h.close()
    }

    @Test("No pointer on any display falls back to the main display's full Rest")
    func mainDisplayFallback() async throws {
        let windows = Box<[SurfaceRecordingWindow]>()
        windows.value = []
        let h = try await startedHarness { producer, zone in
            M3ScheduledRestScreen(producer: producer, timeZone: zone, displaySelection: .allDisplays,
                fullScreen: FixedFullScreenAppDetector.never,
                displays: { [Self.right, Self.primary] },
                selectionEvidence: { .unavailable },
                makeWindow: { display, content in
                    let window = SurfaceRecordingWindow(display: display, content: content)
                    windows.value?.append(window)
                    return window
                },
                focusManager: SilentFocusManager())
        }
        try await h.advance(toMinute: 601)
        let opened = try #require(windows.value)
        #expect(opened.filter { $0.surface == .fullContent }.map(\.displayID) == [1])
        #expect(opened.filter { $0.surface == .cover }.map(\.displayID) == [2])
        await h.close()
    }

    @Test("Main display only: one window with the full Rest, as before, even with the pointer elsewhere")
    func mainDisplayOnlySetting() async throws {
        let windows = Box<[SurfaceRecordingWindow]>()
        windows.value = []
        let h = try await startedHarness { producer, zone in
            M3ScheduledRestScreen(producer: producer, timeZone: zone, displaySelection: .mainDisplay,
                fullScreen: FixedFullScreenAppDetector.never,
                displays: { [Self.primary, Self.right, Self.left] },
                selectionEvidence: { .init(pointerLocation: CGPoint(x: 1_600, y: 500), frontmostWindowDisplayID: 2) },
                makeWindow: { display, content in
                    let window = SurfaceRecordingWindow(display: display, content: content)
                    windows.value?.append(window)
                    return window
                },
                focusManager: SilentFocusManager())
        }
        try await h.advance(toMinute: 601)
        let opened = try #require(windows.value)
        #expect(opened.map(\.displayID) == [1])
        #expect(opened.first?.surface == .fullContent)
        await h.close()
    }

    // MARK: Full-screen apps and the menu bar switch

    @Test("A full-screen app at Rest start makes the whole Rest On-screen; the switch round-trips without records")
    func fullScreenStartsOnScreenAndToggles() async throws {
        let windows = ScheduledBreakWindowIntegrationTests.Windows()
        let detector = ScriptedFullScreenDetector(.detected(displayIDs: [2]))
        let screen = Box<M3ScheduledRestScreen>()
        let h = try await startedHarness { producer, zone in
            let made = M3ScheduledRestScreen(producer: producer, timeZone: zone, displaySelection: .allDisplays,
                                             windows: windows, fullScreen: detector)
            screen.value = made
            return made
        }
        let controller = h.runner.restPresentation
        try await h.advance(toMinute: 601)
        let rest = try #require(M3NativeAskEpisode.current(try h.runSnapshot()))
        #expect(rest.kind == .rest)
        #expect(windows.opened.isEmpty)
        #expect(detector.observations == 1)
        #expect(screen.value?.presentedPhaseID == rest.executionID)
        #expect(controller.restPresentationMode == .onScreen)

        let before = try h.runSnapshot()
        controller.toggleRestPresentation()
        #expect(controller.restPresentationMode == .offScreen)
        #expect(windows.opened == [rest.executionID])
        #expect(try h.runSnapshot() == before)

        controller.toggleRestPresentation()
        #expect(controller.restPresentationMode == .onScreen)
        #expect(windows.closed == [rest.executionID])
        #expect(try h.runSnapshot() == before)

        controller.toggleRestPresentation()
        #expect(controller.restPresentationMode == .offScreen)
        #expect(windows.opened == [rest.executionID, rest.executionID])
        #expect(try h.runSnapshot() == before)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.executionID == rest.executionID)
        #expect(detector.observations == 1)

        // The same Rest ends on schedule; its overlay closes and the switch goes away.
        try await h.advance(toMinute: 616)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .focus)
        #expect(windows.closed == windows.opened)
        #expect(controller.restPresentationMode == nil)
        await h.close()
    }

    @Test("No full-screen app: the overlay opens; switching to On-screen and back changes no records")
    func overlayRoundTrip() async throws {
        let windows = ScheduledBreakWindowIntegrationTests.Windows()
        let detector = ScriptedFullScreenDetector(.notDetected)
        let screen = Box<M3ScheduledRestScreen>()
        let h = try await startedHarness { producer, zone in
            let made = M3ScheduledRestScreen(producer: producer, timeZone: zone, displaySelection: .allDisplays,
                                             windows: windows, fullScreen: detector)
            screen.value = made
            return made
        }
        let controller = h.runner.restPresentation
        try await h.advance(toMinute: 601)
        let rest = try #require(M3NativeAskEpisode.current(try h.runSnapshot()))
        #expect(windows.opened == [rest.executionID])
        #expect(controller.restPresentationMode == .offScreen)
        let before = try h.runSnapshot()

        // A full-screen app appearing mid-Rest leaves the overlay up.
        detector.observation = .detected(displayIDs: [1])
        h.runner.displaysChanged()
        try await h.advance(toMinute: 603)
        #expect(windows.closed.isEmpty)
        #expect(controller.restPresentationMode == .offScreen)
        #expect(detector.observations == 1)

        controller.toggleRestPresentation()
        #expect(controller.restPresentationMode == .onScreen)
        #expect(windows.closed == [rest.executionID])
        controller.toggleRestPresentation()
        #expect(controller.restPresentationMode == .offScreen)
        #expect(windows.opened == [rest.executionID, rest.executionID])
        #expect(try h.runSnapshot() == before)
        #expect(screen.value?.presentedPhaseID == rest.executionID)
        await h.close()
        #expect(controller.restPresentationMode == nil)
    }

    @Test("A full-screen app on an external display with its menu bar showing starts the Rest On-screen")
    func externalFullScreenWithMenuBarStartsOnScreen() async throws {
        let windows = ScheduledBreakWindowIntegrationTests.Windows()
        let ownPID: Int32 = 42
        let list: [[String: Any]] = [
            Self.windowInfo(pid: 1, owner: "Window Server", layer: FullScreenAppHeuristic.menuBarLayer,
                            bounds: CGRect(x: 0, y: 0, width: 1440, height: 24)),
            Self.windowInfo(pid: 1, owner: "Window Server", layer: FullScreenAppHeuristic.menuBarLayer,
                            bounds: CGRect(x: 1440, y: 0, width: 1920, height: 24)),
            Self.windowInfo(pid: 500, owner: "Video", layer: 0, bounds: CGRect(x: 1440, y: 0, width: 1920, height: 1080)),
            Self.windowInfo(pid: 600, owner: "Editor", layer: 0, bounds: CGRect(x: 0, y: 24, width: 1440, height: 876)),
        ]
        let detector = SystemFullScreenAppDetector(
            windowList: { list }, ownPID: ownPID,
            displays: { [FullScreenDisplaySample(id: 1, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900)),
                         FullScreenDisplaySample(id: 2, bounds: CGRect(x: 1440, y: 0, width: 1920, height: 1080))] })
        #expect(detector.observe() == .detected(displayIDs: [2]))
        let h = try await startedHarness { producer, zone in
            M3ScheduledRestScreen(producer: producer, timeZone: zone, displaySelection: .allDisplays,
                                  windows: windows, fullScreen: detector)
        }
        try await h.advance(toMinute: 601)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .rest)
        #expect(windows.opened.isEmpty)
        #expect(h.runner.restPresentation.restPresentationMode == .onScreen)
        await h.close()
    }

    private static func windowInfo(pid: Int32, owner: String, layer: Int, bounds: CGRect) -> [String: Any] {
        [kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowOwnerName as String: owner,
         kCGWindowLayer as String: NSNumber(value: layer), kCGWindowBounds as String: bounds.dictionaryRepresentation,
         kCGWindowAlpha as String: NSNumber(value: 1.0), kCGWindowIsOnscreen as String: NSNumber(value: true)]
    }

    @Test("An unavailable detector keeps today's overlay")
    func unavailableDetectorKeepsOverlay() async throws {
        let windows = ScheduledBreakWindowIntegrationTests.Windows()
        let h = try await startedHarness { producer, zone in
            M3ScheduledRestScreen(producer: producer, timeZone: zone, displaySelection: .allDisplays,
                                  windows: windows, fullScreen: FixedFullScreenAppDetector(observation: .unavailable))
        }
        try await h.advance(toMinute: 601)
        #expect(windows.opened.count == 1)
        await h.close()
    }

    @Test("The executor's menu bar control follows each run's rest screen")
    func executorPublishesTheRestPresentation() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([block(.focus, 540, 600), block(.rest, 600, 615), block(.focus, 615, 660)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        let controller = h.runner.restPresentation
        #expect(controller.restPresentationMode == nil)
        try await h.advance(toMinute: 601)
        #expect(controller.restPresentationMode == .offScreen)
        let before = try h.runSnapshot()
        controller.toggleRestPresentation()
        #expect(controller.restPresentationMode == .onScreen)
        #expect(h.windows.closed == h.windows.opened)
        #expect(try h.runSnapshot() == before)
        try await h.advance(toMinute: 616)
        #expect(controller.restPresentationMode == nil)
        await h.close()
    }

    @Test("A Rest that unlock resumes On-screen gets the menu bar switch, both ways, without new records")
    func unlockResumesOnScreenRestWithSwitch() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([block(.focus, 540, 600), block(.rest, 600, 640), block(.focus, 640, 700)], mode: .automatic)
        try await h.advance(toMinute: 530)
        let display = LockableDisplay(locked: false)
        h.makeRunner(display: display)
        h.runner.start()
        let controller = h.runner.restPresentation
        try await h.advance(toMinute: 601)
        #expect(controller.restPresentationMode == .offScreen)
        #expect(h.windows.opened.count == 1)

        try await h.advance(toMinute: 605)
        display.lockNow()
        await display.monitor?.waitForPendingPresenceBoundaries()
        try await h.advance(toMinute: 610)
        display.unlock()
        await display.monitor?.waitForPendingPresenceBoundaries()

        let resumed = try #require(M3NativeAskEpisode.current(try h.runSnapshot()))
        #expect(resumed.kind == .rest)
        // Resumed On-screen: no overlay, but the switch is offered.
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)
        #expect(controller.restPresentationMode == .onScreen)

        let before = try h.runSnapshot()
        controller.toggleRestPresentation()
        #expect(controller.restPresentationMode == .offScreen)
        #expect(h.windows.opened.last == resumed.executionID)
        #expect(try h.runSnapshot() == before)
        controller.toggleRestPresentation()
        #expect(controller.restPresentationMode == .onScreen)
        #expect(h.windows.closed == h.windows.opened)
        #expect(try h.runSnapshot() == before)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.executionID == resumed.executionID)

        // Off-screen again until the Rest ends on schedule; then the switch goes away.
        controller.toggleRestPresentation()
        try await h.advance(toMinute: 641)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .focus)
        #expect(h.windows.closed == h.windows.opened)
        #expect(controller.restPresentationMode == nil)
        await h.close()
    }

    @Test("The controller ignores a stale screen and toggles only while a Rest is presented")
    func controllerOwnership() {
        final class Target: ScheduledRestPresentationTarget {
            var requests: [ScheduledRestPresentationMode] = []
            func setRestPresentation(_ mode: ScheduledRestPresentationMode) { requests.append(mode) }
        }
        let controller = ScheduledRestPresentationController()
        let old = Target(), new = Target()
        controller.toggleRestPresentation()
        controller.publish(.offScreen, from: old)
        controller.publish(.onScreen, from: new)
        controller.publish(nil, from: old)
        #expect(controller.restPresentationMode == .onScreen)
        controller.toggleRestPresentation()
        #expect(new.requests == [.offScreen] && old.requests.isEmpty)
        controller.publish(nil, from: new)
        #expect(controller.restPresentationMode == nil)
        controller.toggleRestPresentation()
        #expect(new.requests == [.offScreen])
    }
}
#endif
