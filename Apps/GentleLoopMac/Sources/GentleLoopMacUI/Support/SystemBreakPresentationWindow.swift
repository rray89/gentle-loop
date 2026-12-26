import AppKit
import CoreGraphics
import SwiftUI

@MainActor
final class SystemBreakPresentationWindow:
    NSWindow,
    BreakPresentationWindowManaging
{
    let displayID: UInt32

    private let makeContent: (Bool) -> AnyView
    private let onEmergencyEscape: () -> Void
    private let systemUIInsets: @MainActor () -> EdgeInsets
    private var didClose = false
    private var isControlDisplay = false

    override var canBecomeKey: Bool {
        isControlDisplay && !didClose
    }

    override var canBecomeMain: Bool {
        isControlDisplay && !didClose
    }

    init(
        displayID: UInt32,
        frame: CGRect,
        makeContent: @escaping (Bool) -> AnyView,
        onEmergencyEscape: @escaping () -> Void,
        systemUIInsets: (@MainActor () -> EdgeInsets)? = nil
    ) {
        self.displayID = displayID
        self.makeContent = makeContent
        self.onEmergencyEscape = onEmergencyEscape
        self.systemUIInsets = systemUIInsets ?? {
            SystemBreakPresentationDisplays.systemUIInsets(displayID: displayID)
        }
        super.init(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        // Below the menu bar, the Dock and system alerts on purpose. The content
        // keeps its controls out from under them (`breakSystemUIInsets`).
        level = .modalPanel
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ]
        backgroundColor = .windowBackgroundColor
        isOpaque = true
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        title = GentleLoopLocalization.string("break.window.title")
        setAccessibilityLabel(
            GentleLoopLocalization.string("break.accessibility")
        )
        update(frame: frame, isControlDisplay: false)
    }

    func update(frame: CGRect, isControlDisplay: Bool) {
        guard !didClose else { return }
        self.isControlDisplay = isControlDisplay
        // AppKit otherwise adopts the SwiftUI content's ideal size when this controller
        // is installed, shrinking the break screen into a clipped corner of its display.
        let hosting = NSHostingController(
            rootView: makeContent(isControlDisplay)
                .environment(\.breakSystemUIInsets, systemUIInsets())
        )
        hosting.sizingOptions = []
        contentViewController = hosting
        setFrame(frame, display: false)
        hosting.view.frame = CGRect(origin: .zero, size: frame.size)
        hosting.view.layoutSubtreeIfNeeded()
    }

    func orderFront(makeKey: Bool) {
        guard !didClose else { return }
        if makeKey && isControlDisplay {
            makeKeyAndOrderFront(nil)
        } else {
            orderFrontRegardless()
        }
    }

    func relinquishControl() {
        guard isControlDisplay, !didClose else { return }
        update(frame: frame, isControlDisplay: false)
    }

    func closeAndRelease() {
        guard !didClose else {
            return
        }
        relinquishControl()
        didClose = true
        orderOut(nil)
        contentViewController = nil
        contentView = nil
        close()
    }

    override func cancelOperation(_ sender: Any?) {
        guard isControlDisplay, !didClose else { return }
        onEmergencyEscape()
    }

    override func keyDown(with event: NSEvent) {
        guard event.keyCode == 53 else {
            super.keyDown(with: event)
            return
        }
        guard isControlDisplay, !didClose else { return }
        onEmergencyEscape()
    }
}

@MainActor
final class SystemBreakPresentationFocusManager:
    BreakPresentationFocusManaging
{
    private var priorApplication: NSRunningApplication?

    func capturePriorApplication() {
        let current = NSRunningApplication.current
        guard
            let frontmost = NSWorkspace.shared.frontmostApplication,
            frontmost.processIdentifier != current.processIdentifier
        else {
            priorApplication = nil
            return
        }
        priorApplication = frontmost
    }

    func activatePresentation() {
        NSApp.activate()
    }

    func restorePriorApplicationIfAppropriate() {
        defer {
            priorApplication = nil
        }
        let current = NSRunningApplication.current
        guard
            let priorApplication,
            !priorApplication.isTerminated,
            NSWorkspace.shared.frontmostApplication?.processIdentifier
                == current.processIdentifier
        else {
            return
        }
        NSApp.yieldActivation(to: priorApplication)
        _ = priorApplication.activate(
            from: current,
            options: []
        )
    }
}

enum SystemBreakPresentationDisplays {
    @MainActor
    static func current(
        selection: BreakDisplaySelection
    ) -> [BreakPresentationDisplay] {
        let primaryID = CGMainDisplayID()
        let candidates: [BreakPresentationDisplayCandidate] =
            NSScreen.screens.compactMap { screen in
            guard let id = displayID(screen) else {
                return nil
            }
            let mirrorID = CGDisplayMirrorsDisplay(id)
            return BreakPresentationDisplayCandidate(
                id: id,
                frame: screen.frame,
                isPrimary: id == primaryID,
                mirrorsDisplayID:
                    mirrorID == kCGNullDirectDisplay ? nil : mirrorID
            )
            }
        let displays = BreakPresentationDisplayCatalog.logicalDisplays(
            from: candidates
        )
        return BreakPresentationDisplayCatalog.select(
            displays,
            for: selection
        )
    }

    /// How far the menu bar and the Dock reach into a display.
    @MainActor
    static func systemUIInsets(displayID id: UInt32) -> EdgeInsets {
        guard let screen = NSScreen.screens.first(where: { displayID($0) == id }) else {
            return EdgeInsets()
        }
        return systemUIInsets(frame: screen.frame, visibleFrame: screen.visibleFrame)
    }

    static func systemUIInsets(frame: CGRect, visibleFrame: CGRect) -> EdgeInsets {
        EdgeInsets(
            top: max(0, frame.maxY - visibleFrame.maxY),
            leading: max(0, visibleFrame.minX - frame.minX),
            bottom: max(0, visibleFrame.minY - frame.minY),
            trailing: max(0, frame.maxX - visibleFrame.maxX)
        )
    }

    static func displayID(_ screen: NSScreen) -> UInt32? {
        (screen.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")
        ] as? NSNumber)?.uint32Value
    }
}

/// Public APIs only: pointer geometry, and this application's key-window screen
/// when it is frontmost. This adapter does not establish foreign-window screen
/// evidence under the allowed observation boundary; it reports that as absent.
/// no AX prompt, window-list/title/content capture, or running-app scan is used.
enum SystemBreakPresentationSelectionEvidence {
    @MainActor
    static func current() -> BreakPresentationSelectionEvidence {
        let frontmostID: UInt32?
        if let app = NSApp, app.isActive,
           let screen = app.keyWindow?.screen,
           let id = SystemBreakPresentationDisplays.displayID(screen) {
            let mirrorID = CGDisplayMirrorsDisplay(id)
            frontmostID = mirrorID == kCGNullDirectDisplay ? id : mirrorID
        } else {
            frontmostID = nil
        }
        return BreakPresentationSelectionEvidence(
            pointerLocation: NSEvent.mouseLocation,
            frontmostWindowDisplayID: frontmostID
        )
    }
}
