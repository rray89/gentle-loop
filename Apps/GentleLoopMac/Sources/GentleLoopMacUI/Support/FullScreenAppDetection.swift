import AppKit
import CoreGraphics
import Foundation

/// Whether another application is full screen on any display when a
/// scheduled Rest starts. Only `.detected` changes behavior (the Rest starts
/// On-screen); `.notDetected` and `.unavailable` keep the Off-screen overlay.
enum FullScreenAppObservation: Equatable, Sendable {
    case detected(displayIDs: [UInt32])
    case notDetected
    case unavailable

    var isDetected: Bool {
        if case .detected = self { true } else { false }
    }
}

@MainActor
protocol FullScreenAppDetecting {
    func observe() -> FullScreenAppObservation
}

/// A fixed answer, for tests and for callers with no detector.
struct FixedFullScreenAppDetector: FullScreenAppDetecting {
    let observation: FullScreenAppObservation

    static let never = Self(observation: .notDetected)

    func observe() -> FullScreenAppObservation { observation }
}

/// One logical display in Core Graphics global coordinates (origin at the
/// top-left of the main display, y grows downward), as the window list uses.
struct FullScreenDisplaySample: Equatable, Sendable {
    let id: UInt32
    let bounds: CGRect
    /// The camera-housing safe-area height. A full-screen window on a notched
    /// built-in display usually starts below it.
    var topInset: CGFloat = 0
}

/// The only window facts read: no titles, no contents.
struct FullScreenWindowSample: Equatable, Sendable {
    let ownerPID: Int32
    let ownerName: String?
    let layer: Int
    let bounds: CGRect
    var alpha: Double = 1
    var isOnScreen: Bool = true
}

/// A permission-free heuristic over the on-screen window list.
///
/// A display counts as showing a full-screen app when another application's
/// ordinary (layer 0), visible window covers it: same left, right and bottom
/// edges as the display, and either
/// 1. a top edge at the display's top edge. This holds whether or not the menu
///    bar is showing: in a full-screen Space the menu bar slides in over the
///    window (pointer at the top edge) and the window keeps the whole display
///    frame, while an ordinary titled window is always kept below a visible
///    menu bar; or
/// 2. a top edge within the display's camera-housing safe area, and no menu
///    bar (main-menu layer) showing along that display's top. A full-screen
///    app on a notched display starts below the housing; with the menu bar
///    showing, that frame is the same as a zoomed window's and is not counted.
///
/// Gentle Loop's own windows, the desktop and Finder, and system surfaces
/// (Dock, Window Server, Stage Manager, Control Center) never count.
///
/// Known limits: a full-screen window drawn above layer 0 (some games and
/// slideshow modes) is not seen. When full screen keeps the menu bar always
/// shown ("Automatically hide and show the menu bar: Never"), or on a notched
/// display while the menu bar is showing, the full-screen window starts below
/// the menu bar: its frame then equals a zoomed window with the Dock elsewhere,
/// and the window list cannot tell them apart without Accessibility or private
/// Spaces APIs, so it is not counted. On a display with no menu bar of its own
/// (separate Spaces off, or auto-hidden menu bar) a borderless window filling
/// the whole display counts as full screen.
enum FullScreenAppHeuristic {
    static let ordinaryWindowLayer = 0
    static let menuBarLayer = Int(CGWindowLevelForKey(.mainMenuWindow))
    static let tolerance: CGFloat = 1
    static let excludedOwners: Set<String> = [
        "Window Server", "WindowServer", "Dock", "Finder", "WindowManager",
        "Control Center", "SystemUIServer", "Notification Center",
    ]

    static func fullScreenDisplayIDs(
        displays: [FullScreenDisplaySample],
        windows: [FullScreenWindowSample],
        ownPID: Int32
    ) -> [UInt32] {
        let visible = windows.filter {
            $0.isOnScreen && $0.alpha > 0 && $0.bounds.width > 0 && $0.bounds.height > 0
        }
        return displays.compactMap { display in
            let menuBarShown = visible.contains { isMenuBar($0, on: display) }
            let covered = visible.contains { window in
                guard window.ownerPID != ownPID,
                      window.layer == ordinaryWindowLayer,
                      !excludedOwners.contains(window.ownerName ?? "") else { return false }
                switch coverage(window.bounds, display) {
                case .wholeDisplay: return true
                case .belowCameraHousing: return !menuBarShown
                case nil: return false
                }
            }
            return covered ? display.id : nil
        }
    }

    enum Coverage: Equatable { case wholeDisplay, belowCameraHousing }

    static func coverage(_ window: CGRect, _ display: FullScreenDisplaySample) -> Coverage? {
        let bounds = display.bounds
        let inset = max(0, display.topInset)
        guard abs(window.minX - bounds.minX) <= tolerance,
              abs(window.maxX - bounds.maxX) <= tolerance,
              abs(window.maxY - bounds.maxY) <= tolerance,
              window.minY >= bounds.minY - tolerance else { return nil }
        if window.minY <= bounds.minY + tolerance { return .wholeDisplay }
        return window.minY <= bounds.minY + inset + tolerance ? .belowCameraHousing : nil
    }

    static func isMenuBar(_ window: FullScreenWindowSample, on display: FullScreenDisplaySample) -> Bool {
        guard window.layer == menuBarLayer else { return false }
        let bounds = display.bounds
        return abs(window.bounds.minY - bounds.minY) <= tolerance
            && window.bounds.minX < bounds.maxX
            && window.bounds.maxX > bounds.minX
    }
}

/// Reads `CGWindowListCopyWindowInfo` once per call: owner PID and name,
/// layer, bounds, alpha. Window names and contents are never read, and no
/// permission is requested. A missing list reports `.unavailable`.
struct SystemFullScreenAppDetector: FullScreenAppDetecting {
    private let windowList: @MainActor () -> [[String: Any]]?
    private let ownPID: Int32
    private let displays: @MainActor () -> [FullScreenDisplaySample]

    init() {
        windowList = { CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] }
        ownPID = NSRunningApplication.current.processIdentifier
        displays = { Self.displays() }
    }

    #if DEBUG
    /// The real adapter over an injected window list and displays.
    init(windowList: @escaping @MainActor () -> [[String: Any]]?, ownPID: Int32,
         displays: @escaping @MainActor () -> [FullScreenDisplaySample]) {
        self.windowList = windowList
        self.ownPID = ownPID
        self.displays = displays
    }
    #endif

    func observe() -> FullScreenAppObservation {
        guard let list = windowList() else { return .unavailable }
        let displays = displays()
        guard !displays.isEmpty else { return .unavailable }
        let windows = list.compactMap(Self.sample)
        let ids = FullScreenAppHeuristic.fullScreenDisplayIDs(
            displays: displays, windows: windows, ownPID: ownPID)
        return ids.isEmpty ? .notDetected : .detected(displayIDs: ids)
    }

    static func sample(_ info: [String: Any]) -> FullScreenWindowSample? {
        guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
              let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary) else { return nil }
        return FullScreenWindowSample(
            ownerPID: pid,
            ownerName: info[kCGWindowOwnerName as String] as? String,
            layer: layer,
            bounds: bounds,
            alpha: (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1,
            isOnScreen: (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? true)
    }

    @MainActor
    static func displays() -> [FullScreenDisplaySample] {
        var seen = Set<UInt32>()
        return NSScreen.screens.compactMap { screen in
            guard let id = SystemBreakPresentationDisplays.displayID(screen),
                  CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay,
                  seen.insert(id).inserted else { return nil }
            return FullScreenDisplaySample(id: id, bounds: CGDisplayBounds(id),
                                           topInset: screen.safeAreaInsets.top)
        }
    }
}
