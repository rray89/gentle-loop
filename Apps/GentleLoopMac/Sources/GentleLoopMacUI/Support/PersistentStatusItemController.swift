import AppKit
import OSLog
import SwiftUI

struct StatusItemInstallationGate {
    private(set) var isInstalled = false

    mutating func beginInstallation() -> Bool {
        guard !isInstalled else {
            return false
        }
        isInstalled = true
        return true
    }

    mutating func didRemoveItem() {
        isInstalled = false
    }
}

/// Closes the open status popover on a click in another app. A transient
/// popover sees outside clicks only while Gentle Loop is the active app, and
/// opening it from the menu bar leaves the other app active.
@MainActor
struct PopoverOutsideClickDismissal {
    /// The monitor reports each click's own screen location.
    typealias Install = @MainActor (_ onClick: @escaping @MainActor (NSPoint) -> Void) -> Any?
    typealias Remove = @MainActor (Any) -> Void

    private let install: Install
    private let remove: Remove
    private var monitor: Any?

    init(install: @escaping Install, remove: @escaping Remove) {
        self.install = install
        self.remove = remove
    }

    var isWatching: Bool { monitor != nil }

    /// `isOnStatusItem` tells a click on Gentle Loop's own menu-bar button
    /// apart: that click reaches the global monitor on some macOS versions and
    /// is the button's own toggle, so it must not close the popover first.
    mutating func popoverDidShow(
        isOnStatusItem: @escaping @MainActor (NSPoint) -> Bool,
        close: @escaping @MainActor () -> Void
    ) {
        guard monitor == nil else { return }
        monitor = install { location in
            guard !isOnStatusItem(location) else { return }
            close()
        }
    }

    /// Whether a click at `location` (screen coordinates) hit the status
    /// button's window. A click at the very top of the screen lands on the
    /// window's top edge, so `maxY` counts; `minY` is the first row below the
    /// menu bar and `maxX` the next item, so both stay outside.
    static func isOnStatusItem(_ location: NSPoint, buttonWindowFrame: NSRect?) -> Bool {
        guard let frame = buttonWindowFrame else { return false }
        return location.x >= frame.minX && location.x < frame.maxX
            && location.y > frame.minY && location.y <= frame.maxY
    }

    mutating func popoverDidClose() {
        guard let monitor else { return }
        remove(monitor)
        self.monitor = nil
    }

    static func live() -> Self {
        Self(
            install: { onClick in
                NSEvent.addGlobalMonitorForEvents(
                    matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
                ) { event in
                    // Global events carry no window: the location is on screen.
                    let location = event.locationInWindow
                    MainActor.assumeIsolated { onClick(location) }
                }
            },
            remove: { NSEvent.removeMonitor($0) }
        )
    }
}

/// Owns Gentle Loop's one persistent menu-bar surface without delegating
/// visibility to Control Center's managed `MenuBarExtra` placement.
@MainActor
public final class PersistentStatusItemController: NSObject {
    private static let labelHorizontalPadding: CGFloat = 8
    private static let logger = Logger(
        subsystem: "com.gentleloop.mac",
        category: "status-item"
    )

    private let accessibilityIdentifier: String
    private let accessibilityLabel: String
    private let makeLabel: @MainActor () -> AnyView
    private let makeContent: @MainActor () -> AnyView

    private var installationGate = StatusItemInstallationGate()
    private var statusItem: NSStatusItem?
    private var labelView: PassThroughHostingView?
    private var popover: NSPopover?
    private var outsideClickDismissal = PopoverOutsideClickDismissal.live()

    public init(
        accessibilityIdentifier: String,
        accessibilityLabel: String,
        label: @escaping @MainActor () -> AnyView,
        content: @escaping @MainActor () -> AnyView
    ) {
        self.accessibilityIdentifier = accessibilityIdentifier
        self.accessibilityLabel = accessibilityLabel
        makeLabel = label
        makeContent = content
        super.init()
    }

    public func install() {
        guard installationGate.beginInstallation() else {
            return
        }

        let item = NSStatusBar.system.statusItem(
            withLength: NSStatusItem.variableLength
        )
        guard let button = item.button else {
            NSStatusBar.system.removeStatusItem(item)
            installationGate.didRemoveItem()
            Self.logger.error(
                "Could not create the native status-item button"
            )
            return
        }

        let labelView = PassThroughHostingView(rootView: makeLabel())
        labelView.translatesAutoresizingMaskIntoConstraints = false
        labelView.setContentHuggingPriority(.required, for: .horizontal)
        labelView.setContentCompressionResistancePriority(
            .required,
            for: .horizontal
        )
        labelView.fittingWidthDidChange = { [weak item] fittingWidth in
            item?.length = ceil(fittingWidth)
                + Self.labelHorizontalPadding
        }
        button.addSubview(labelView)
        NSLayoutConstraint.activate([
            labelView.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            labelView.centerYAnchor.constraint(
                equalTo: button.centerYAnchor
            ),
        ])
        labelView.layoutSubtreeIfNeeded()
        labelView.reportFittingWidthIfNeeded()

        button.target = self
        button.action = #selector(togglePopover(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.setAccessibilityIdentifier(accessibilityIdentifier)
        button.setAccessibilityLabel(accessibilityLabel)
        button.setAccessibilityHelp(
            "Opens the Gentle Loop status controls"
        )

        let contentController = NSHostingController(rootView: makeContent())
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = contentController
        contentController.view.layoutSubtreeIfNeeded()
        let fittingSize = contentController.view.fittingSize
        if fittingSize.width > 0, fittingSize.height > 0 {
            popover.contentSize = fittingSize
        }

        statusItem = item
        self.labelView = labelView
        self.popover = popover
        Self.logger.info("Installed the native status item")
    }

    public func uninstall() {
        guard let statusItem else {
            return
        }

        popover?.performClose(nil)
        outsideClickDismissal.popoverDidClose()
        NSStatusBar.system.removeStatusItem(statusItem)
        self.statusItem = nil
        labelView = nil
        popover = nil
        installationGate.didRemoveItem()
        Self.logger.info("Removed the native status item")
    }

    @objc
    private func togglePopover(_ sender: Any?) {
        guard
            let button = statusItem?.button,
            let popover
        else {
            return
        }

        if popover.isShown {
            popover.performClose(sender)
        } else {
            // A popover takes the menu bar's appearance, not the app's. Follow
            // the Appearance setting; nil (System) keeps the menu bar's.
            popover.appearance = NSApplication.shared.appearance
            popover.show(
                relativeTo: button.bounds,
                of: button,
                preferredEdge: .minY
            )
            // `show` returns without showing when the button is not visible;
            // then there is no close to remove a monitor.
            guard popover.isShown else { return }
            outsideClickDismissal.popoverDidShow(
                isOnStatusItem: { [weak button] location in
                    PopoverOutsideClickDismissal.isOnStatusItem(
                        location, buttonWindowFrame: button?.window?.frame
                    )
                },
                close: { [weak popover] in popover?.performClose(nil) }
            )
        }
    }
}

extension PersistentStatusItemController: NSPopoverDelegate {
    // Every close path ends here: toggle, Escape, transient, outside click.
    public nonisolated func popoverDidClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            outsideClickDismissal.popoverDidClose()
        }
    }
}

@MainActor
private final class PassThroughHostingView: NSHostingView<AnyView> {
    var fittingWidthDidChange: ((CGFloat) -> Void)?
    private var lastReportedFittingWidth: CGFloat?

    override func layout() {
        super.layout()
        reportFittingWidthIfNeeded()
    }

    func reportFittingWidthIfNeeded() {
        let width = fittingSize.width
        guard
            width.isFinite,
            width > 0,
            lastReportedFittingWidth.map({ abs($0 - width) > 0.5 })
                ?? true
        else {
            return
        }

        lastReportedFittingWidth = width
        fittingWidthDidChange?(width)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}
