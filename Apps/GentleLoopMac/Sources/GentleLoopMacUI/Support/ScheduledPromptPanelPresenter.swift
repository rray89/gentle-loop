import AppKit
import SwiftUI

/// The window the presenter drives. Production uses `ScheduledPromptPanel`;
/// tests inject a recording double so no window reaches the desktop.
@MainActor
protocol ScheduledPromptPanelHosting: AnyObject {
    /// Installs `content` and returns the card's fitting size.
    func install(_ content: ScheduledPromptContent) -> CGSize
    func place(at frame: CGRect)
    /// Orders the panel in without making it key or activating the app.
    /// Returns whether the panel is now visible.
    func orderFrontWithoutActivating() -> Bool
    func orderOut()
    /// Orders the panel out at once, with no closing animation, so it leaves
    /// the screen even if the main thread is busy right after.
    func orderOutImmediately()
}

extension ScheduledPromptPanelHosting {
    func orderOutImmediately() { orderOut() }
}

/// Borderless, non-activating floating panel that joins every Space,
/// including full-screen app Spaces, and never activates Gentle Loop.
@MainActor
final class ScheduledPromptPanel: NSPanel, ScheduledPromptPanelHosting {
    static let windowLevel: NSWindow.Level = .statusBar
    static let windowCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces,
        .fullScreenAuxiliary,
        .stationary,
        .ignoresCycle,
    ]

    private let hostingView: ScheduledPromptHostingView

    init() {
        hostingView = ScheduledPromptHostingView(rootView: AnyView(EmptyView()))
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        // isFloatingPanel resets the level to .floating; set the level after.
        isFloatingPanel = true
        level = Self.windowLevel
        collectionBehavior = Self.windowCollectionBehavior
        // Showing never makes the panel key. A deliberate click may (the
        // panel is key-capable), which is what lets Return/Escape reach the
        // card; SwiftUI only routes those shortcuts while the panel is key.
        becomesKeyOnlyIfNeeded = false
        worksWhenModal = true
        hidesOnDeactivate = false
        isMovable = false
        isMovableByWindowBackground = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        animationBehavior = .utilityWindow
        setAccessibilityLabel("Gentle Loop prompt")
        contentView = hostingView
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    var installedHostingView: NSView { hostingView }

    func install(_ content: ScheduledPromptContent) -> CGSize {
        hostingView.rootView = AnyView(ScheduledPromptCardView(content: content))
        hostingView.layoutSubtreeIfNeeded()
        return hostingView.fittingSize
    }

    func place(at frame: CGRect) {
        setFrame(frame, display: true)
        hostingView.frame = CGRect(origin: .zero, size: frame.size)
        // The shadow follows the rounded card's alpha; refresh it whenever
        // the content or size changes.
        invalidateShadow()
    }

    func orderFrontWithoutActivating() -> Bool {
        orderFrontRegardless()
        return isVisible
    }

    func orderOut() {
        orderOut(nil)
    }

    /// The utility-window fade is driven by the main run loop: started just
    /// before work that keeps the main thread, it would leave the card on
    /// screen until that work ends.
    func orderOutImmediately() {
        let behavior = animationBehavior
        animationBehavior = .none
        orderOut(nil)
        animationBehavior = behavior
    }
}

/// Lets the first click on Start/Skip act even though the panel is not key
/// and Gentle Loop is not the active app.
@MainActor
final class ScheduledPromptHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// App-drawn, notification-style prompt at the top centre of the display that
/// holds the pointer. An Ask First prompt stays until Start, Skip or Close is
/// clicked or the caller dismisses it. A heads-up hides itself after
/// `headsUpDisplayDuration`, and the user can close it sooner.
@MainActor
public final class ScheduledPromptPanelPresenter: ScheduledPromptPresenting {
    /// How long a heads-up stays on screen before it hides itself.
    static let headsUpDisplayDuration: TimeInterval = 5

    private let pointerLocation: @MainActor () -> CGPoint
    private let screens: @MainActor () -> [ScheduledPromptScreen]
    private let makePanel: @MainActor () -> any ScheduledPromptPanelHosting
    private var panel: (any ScheduledPromptPanelHosting)?
    private let notificationCenter: NotificationCenter
    private var screenObserver: NSObjectProtocol?
    private let runAfter: @MainActor (
        TimeInterval, @escaping @MainActor () -> Void
    ) -> Void
    private var autoHideToken: UUID?
    /// Runs a clicked button's action once the hidden card has left the
    /// screen. The action records the answer on the main thread; started in
    /// the click itself, it would keep the card up until the record is done.
    private let afterHiding: @MainActor (@escaping @MainActor () -> Void) -> Void
    /// One display frame: the run loop waits once, so the window server
    /// takes the hidden card (and any pending drawing) before the action.
    static let hidingTurn: TimeInterval = 1.0 / 60

    private struct Visible {
        let content: ScheduledPromptContent
        var screen: ScheduledPromptScreen?
        var frame: CGRect?
    }

    private var visible: Visible?

    /// Live presenter: reads the pointer from `NSEvent.mouseLocation` and the
    /// displays from `NSScreen.screens`, and follows display changes.
    public convenience init() {
        self.init(
            pointerLocation: { NSEvent.mouseLocation },
            screens: ScheduledPromptPanelPresenter.liveScreens
        )
    }

    /// Presenter with an injected pointer and display source (global AppKit
    /// coordinates, as `NSEvent.mouseLocation` and `NSScreen.frame` use).
    public convenience init(
        pointerLocation: @escaping @MainActor () -> CGPoint,
        screens: @escaping @MainActor () -> [ScheduledPromptScreen]
    ) {
        self.init(
            pointerLocation: pointerLocation,
            screens: screens,
            makePanel: { ScheduledPromptPanel() },
            notificationCenter: .default,
            runAfter: { delay, action in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    MainActor.assumeIsolated { action() }
                }
            },
            afterHiding: { action in
                DispatchQueue.main.asyncAfter(deadline: .now() + ScheduledPromptPanelPresenter.hidingTurn) {
                    MainActor.assumeIsolated { action() }
                }
            }
        )
    }

    init(
        pointerLocation: @escaping @MainActor () -> CGPoint,
        screens: @escaping @MainActor () -> [ScheduledPromptScreen],
        makePanel: @escaping @MainActor () -> any ScheduledPromptPanelHosting,
        notificationCenter: NotificationCenter,
        runAfter: @escaping @MainActor (
            TimeInterval, @escaping @MainActor () -> Void
        ) -> Void,
        afterHiding: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { $0() }
    ) {
        self.afterHiding = afterHiding
        self.pointerLocation = pointerLocation
        self.screens = screens
        self.makePanel = makePanel
        self.notificationCenter = notificationCenter
        self.runAfter = runAfter
        screenObserver = notificationCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            // AppKit posts this on the main thread; handle it synchronously
            // there so the panel never lingers on a removed display.
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.screenParametersDidChange()
                }
            } else {
                Task { @MainActor in
                    self?.screenParametersDidChange()
                }
            }
        }
    }

    isolated deinit {
        if let screenObserver {
            notificationCenter.removeObserver(screenObserver)
        }
        panel?.orderOut()
    }

    public var visiblePromptID: String? { visible?.content.id }

    @discardableResult
    public func show(_ content: ScheduledPromptContent) -> Bool {
        if visible?.content.id == content.id {
            return update(content)
        }
        // A new prompt replaces whatever was showing, even if it cannot be
        // shown itself: the caller has moved on from the old one.
        hidePanel()
        guard let screen = ScheduledPromptLayout.screen(
            containing: pointerLocation(),
            in: screens()
        ) else {
            return false
        }
        let shown = present(content, on: screen)
        if shown, content.kind == .headsUp { armAutoHide(for: content.id) }
        return shown
    }

    @discardableResult
    public func update(_ content: ScheduledPromptContent) -> Bool {
        guard let current = visible, current.content.id == content.id else {
            return false
        }
        guard let screen = currentScreen(preferring: current.screen) else {
            // No display right now: keep the content so a returning display
            // shows it again.
            visible = Visible(content: content, screen: nil, frame: nil)
            panel?.orderOut()
            return false
        }
        return present(content, on: screen)
    }

    public func dismiss(id: String) {
        guard visible?.content.id == id else { return }
        hidePanel()
    }

    /// Re-place the visible prompt after displays are added, removed, moved
    /// or resized. A prompt whose display disappeared moves to the display
    /// that holds the pointer.
    func screenParametersDidChange() {
        guard let current = visible else { return }
        guard let screen = currentScreen(preferring: current.screen) else {
            visible?.screen = nil
            visible?.frame = nil
            panel?.orderOut()
            return
        }
        _ = present(current.content, on: screen)
    }

    // MARK: - Private

    private func present(
        _ content: ScheduledPromptContent,
        on screen: ScheduledPromptScreen
    ) -> Bool {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        let size = panel.install(actionGuarded(content))
        let frame = ScheduledPromptLayout.frame(size: size, on: screen)
        guard frame.width > 0, frame.height > 0 else {
            hidePanel()
            return false
        }
        panel.place(at: frame)
        guard panel.orderFrontWithoutActivating() else {
            hidePanel()
            return false
        }
        visible = Visible(content: content, screen: screen, frame: frame)
        return true
    }

    /// The prompt's display if it still exists (matched by frame, with its
    /// visible frame refreshed), otherwise the display holding the pointer.
    private func currentScreen(
        preferring previous: ScheduledPromptScreen?
    ) -> ScheduledPromptScreen? {
        let available = screens()
        if let previous,
           let same = available.first(where: { $0.frame == previous.frame })
        {
            return same
        }
        return ScheduledPromptLayout.screen(
            containing: pointerLocation(),
            in: available
        )
    }

    /// Wraps the caller's actions so a click hides the prompt first and only
    /// the first click for the visible prompt reaches the caller. The card
    /// leaves the screen at once; the caller hears of the click one display
    /// frame later (`afterHiding`).
    private func actionGuarded(
        _ content: ScheduledPromptContent
    ) -> ScheduledPromptContent {
        let id = content.id
        return ScheduledPromptContent(
            id: content.id,
            kind: content.kind,
            blockKind: content.blockKind,
            title: content.title,
            subtitle: content.subtitle,
            onStart: { [weak self] in
                self?.consumeAction(for: id) { $0.onStart() }
            },
            onSkip: { [weak self] in
                self?.consumeAction(for: id) { $0.onSkip() }
            },
            onStartOnScreen: { [weak self] in
                self?.consumeAction(for: id) { $0.onStartOnScreen() }
            },
            onClose: { [weak self] in
                self?.close(id: id)
            }
        )
    }

    /// The user closed the visible prompt: hide it and tell the caller once.
    /// Unlike Start/Skip this works for a heads-up too.
    private func close(id: String) {
        guard let current = visible, current.content.id == id,
              current.frame != nil
        else {
            return
        }
        hidePanel()
        current.content.onClose()
    }

    private func armAutoHide(for id: String) {
        let token = UUID()
        autoHideToken = token
        runAfter(Self.headsUpDisplayDuration) { [weak self] in
            guard let self, self.autoHideToken == token,
                  self.visible?.content.id == id
            else {
                return
            }
            self.hidePanel()
        }
    }

    private func consumeAction(
        for id: String,
        _ action: @escaping @MainActor (ScheduledPromptContent) -> Void
    ) {
        guard let current = visible,
              current.content.id == id,
              current.content.kind == .askToStart,
              current.frame != nil
        else {
            return
        }
        hidePanel(immediately: true)
        let content = current.content
        afterHiding { action(content) }
    }

    private func hidePanel(immediately: Bool = false) {
        visible = nil
        autoHideToken = nil
        if immediately { panel?.orderOutImmediately() } else { panel?.orderOut() }
    }

    private static func liveScreens() -> [ScheduledPromptScreen] {
        NSScreen.screens.map {
            ScheduledPromptScreen(frame: $0.frame, visibleFrame: $0.visibleFrame)
        }
    }

    #if DEBUG
    // MARK: - Test inspection

    var visibleFrame: CGRect? { visible?.frame }
    var visibleScreen: ScheduledPromptScreen? { visible?.screen }
    #endif
}
