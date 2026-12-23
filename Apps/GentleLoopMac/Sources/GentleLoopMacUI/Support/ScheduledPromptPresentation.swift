import AppKit
import Foundation

/// What a scheduled-transition prompt asks of the user.
public enum ScheduledPromptKind: Equatable, Sendable {
    /// Ask First: the block is due and waits for Start or Skip.
    case askToStart
    /// Informational preview shown about five minutes ahead. No buttons.
    case headsUp
}

/// The scheduled block the prompt is about.
public enum ScheduledPromptBlockKind: Equatable, Sendable {
    case focus
    case rest
}

/// Display content for one app-drawn prompt. The presenter never decides
/// execution; it only reports which button the user pressed.
public struct ScheduledPromptContent {
    /// Stable identity of the prompted occurrence. Re-showing the same id
    /// updates the visible prompt in place; a different id replaces it.
    public let id: String
    public let kind: ScheduledPromptKind
    public let blockKind: ScheduledPromptBlockKind
    public let title: String
    public let subtitle: String
    public let onStart: @MainActor () -> Void
    public let onSkip: @MainActor () -> Void
    /// Start On-Screen Rest, offered on a Rest's Ask First prompt only: the
    /// same Start, with the Rest shown On-screen (no overlay) from the outset.
    public let onStartOnScreen: @MainActor () -> Void
    /// The user closed the prompt (the close button, or a click on the card;
    /// Escape too once the card has keyboard focus). Closing only hides it: it is neither Start nor Skip, and an
    /// Ask First prompt stays pending for its later reminder.
    public let onClose: @MainActor () -> Void

    public init(
        id: String,
        kind: ScheduledPromptKind,
        blockKind: ScheduledPromptBlockKind,
        title: String,
        subtitle: String,
        onStart: @escaping @MainActor () -> Void = {},
        onSkip: @escaping @MainActor () -> Void = {},
        onStartOnScreen: @escaping @MainActor () -> Void = {},
        onClose: @escaping @MainActor () -> Void = {}
    ) {
        self.id = id
        self.kind = kind
        self.blockKind = blockKind
        self.title = title
        self.subtitle = subtitle
        self.onStart = onStart
        self.onSkip = onSkip
        self.onStartOnScreen = onStartOnScreen
        self.onClose = onClose
    }

    /// Builds the standard copy for a scheduled block. Times are formatted
    /// with the caller's time zone and locale so the prompt matches the plan.
    public static func scheduled(
        id: String,
        kind: ScheduledPromptKind,
        blockKind: ScheduledPromptBlockKind,
        start: Date,
        end: Date,
        timeZone: TimeZone,
        locale: Locale,
        onStart: @escaping @MainActor () -> Void = {},
        onSkip: @escaping @MainActor () -> Void = {},
        onStartOnScreen: @escaping @MainActor () -> Void = {}
    ) -> ScheduledPromptContent {
        ScheduledPromptContent(
            id: id,
            kind: kind,
            blockKind: blockKind,
            title: title(kind: kind, blockKind: blockKind),
            subtitle: subtitle(
                blockKind: blockKind,
                start: start,
                end: end,
                timeZone: timeZone,
                locale: locale
            ),
            onStart: onStart,
            onSkip: onSkip,
            onStartOnScreen: onStartOnScreen
        )
    }

    static func title(
        kind: ScheduledPromptKind,
        blockKind: ScheduledPromptBlockKind
    ) -> String {
        switch (kind, blockKind) {
        case (.askToStart, .focus): "Time to focus"
        case (.askToStart, .rest): "Time to rest"
        case (.headsUp, .focus): "Focus starts soon"
        case (.headsUp, .rest): "Rest starts soon"
        }
    }

    static func blockName(_ blockKind: ScheduledPromptBlockKind) -> String {
        switch blockKind {
        case .focus: "Focus"
        case .rest: "Rest"
        }
    }

    /// "Rest · 14:00–14:10" in the given time zone and locale.
    static func subtitle(
        blockKind: ScheduledPromptBlockKind,
        start: Date,
        end: Date,
        timeZone: TimeZone,
        locale: Locale
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        let range = "\(formatter.string(from: start))–\(formatter.string(from: end))"
        return "\(blockName(blockKind)) · \(range)"
    }

    var startLabel: String { "Start" }
    var skipLabel: String { "Skip" }
    var startAccessibilityLabel: String { "Start \(Self.blockName(blockKind))" }
    var skipAccessibilityLabel: String { "Skip \(Self.blockName(blockKind))" }
    var closeAccessibilityLabel: String { "Close" }
    var startOnScreenLabel: String { "Start On-Screen Rest" }
    var startOnScreenAccessibilityLabel: String { startOnScreenLabel }
    var hasActions: Bool { kind == .askToStart }
    /// Only a Rest can start On-screen; Focus keeps Skip and Start.
    var offersOnScreenStart: Bool { hasActions && blockKind == .rest }
}

/// Replaceable presentation seam for scheduled-transition prompts. The
/// execution layer talks only to this protocol, so the surface (top-right
/// notification-style panel today, a menu-bar speech bubble later) can change
/// without touching execution logic.
@MainActor
public protocol ScheduledPromptPresenting: AnyObject {
    /// Shows `content`, or updates in place when its id is already visible.
    /// A different id replaces the visible prompt. Returns false when nothing
    /// could be shown (for example, no screen), so the caller can fall back.
    @discardableResult
    func show(_ content: ScheduledPromptContent) -> Bool

    /// Updates the visible prompt with the same id. Returns false when no
    /// prompt with that id is visible; nothing is shown in that case.
    @discardableResult
    func update(_ content: ScheduledPromptContent) -> Bool

    /// Removes the prompt with `id` if it is the visible one.
    func dismiss(id: String)

    /// The id of the prompt currently visible, if any.
    var visiblePromptID: String? { get }
}

/// One display as the presenter sees it, in global AppKit coordinates
/// (origin bottom-left of the primary display; others may be negative).
public struct ScheduledPromptScreen: Equatable, Sendable {
    public let frame: CGRect
    public let visibleFrame: CGRect

    public init(frame: CGRect, visibleFrame: CGRect) {
        self.frame = frame
        self.visibleFrame = visibleFrame
    }
}

/// Pure placement math: top centre of the pointer's display, just below the
/// menu bar (on a notched display, just below the notch), clear of the
/// top-right corner where macOS notification banners appear.
enum ScheduledPromptLayout {
    static let cardWidth: CGFloat = 360
    /// A Rest's Ask First card is wider: its third button, Start On-Screen
    /// Rest, needs the room for all three to stay on one row.
    static let threeButtonCardWidth: CGFloat = 400

    static func cardWidth(for content: ScheduledPromptContent) -> CGFloat {
        content.offersOnScreenStart ? threeButtonCardWidth : cardWidth
    }
    /// Minimum gap from the visible frame's left and right edges.
    static let sideInset: CGFloat = 16
    /// Gap below the menu bar (top of the visible frame).
    static let topInset: CGFloat = 10

    /// The display containing `pointer`; the first display when the pointer
    /// is on none of them (for example, between displays); nil without any.
    static func screen(
        containing pointer: CGPoint,
        in screens: [ScheduledPromptScreen]
    ) -> ScheduledPromptScreen? {
        // NSRect.contains excludes maxX/maxY. Treat a pointer on the top or
        // right edge as belonging to that display, as NSEvent can report it.
        screens.first { screen in
            let frame = screen.frame
            return pointer.x >= frame.minX && pointer.x <= frame.maxX
                && pointer.y >= frame.minY && pointer.y <= frame.maxY
        } ?? screens.first
    }

    static func frame(
        size: CGSize,
        on screen: ScheduledPromptScreen
    ) -> CGRect {
        let visible = screen.visibleFrame
        let width = min(size.width, max(0, visible.width - 2 * sideInset))
        let height = min(size.height, max(0, visible.height - 2 * topInset))
        // Centred on the display (where the notch is), not on the visible
        // frame, which a side Dock shifts; then kept inside the visible frame.
        let centred = screen.frame.midX - width / 2
        let x = min(
            max(centred, visible.minX + sideInset),
            visible.maxX - sideInset - width
        )
        return CGRect(
            x: x,
            y: visible.maxY - topInset - height,
            width: width,
            height: height
        )
    }
}
