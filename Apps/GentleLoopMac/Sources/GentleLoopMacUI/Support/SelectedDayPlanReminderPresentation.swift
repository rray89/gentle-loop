import AppKit
import SwiftUI

import GentleLoopCore

/// The presentation decision seam: either foreground surface is sufficient;
/// system fallback is legal only when both independently fail.
public struct SelectedDayPlanReminderForegroundDeliveryOutcome:
    Equatable,
    Sendable
{
    public let companionDelivered: Bool
    public let toastDelivered: Bool

    public init(companionDelivered: Bool, toastDelivered: Bool) {
        self.companionDelivered = companionDelivered
        self.toastDelivered = toastDelivered
    }

    public var requiresSystemFallback: Bool {
        !companionDelivered && !toastDelivered
    }
}

enum SelectedDayPlanReminderForegroundSurface: Equatable {
    case companion
    case toast

    static func preferred(companionFrame: CGRect?) -> Self {
        companionFrame == nil ? .toast : .companion
    }

    var inactiveSurface: Self {
        switch self {
        case .companion: .toast
        case .toast: .companion
        }
    }
}

/// Tracks only the currently visible foreground reminder kind. Keeping this
/// separate from NSPanel ownership makes replacement/idle teardown explicit
/// and testable without fabricating display hardware.
struct SelectedDayPlanReminderForegroundSurfaceState: Equatable {
    private(set) var active: SelectedDayPlanReminderForegroundSurface?

    mutating func replace(with surface: SelectedDayPlanReminderForegroundSurface) -> SelectedDayPlanReminderForegroundSurface? {
        let prior = active
        active = surface
        return prior == surface ? nil : prior
    }

    mutating func hideAll() -> SelectedDayPlanReminderForegroundSurface? {
        defer { active = nil }
        return active
    }
}

enum SelectedDayPlanReminderInteractionPhase: Equatable {
    case hidden
    case quickHeadsUp
    case trackingAction
    case frozenAction
}

enum SelectedDayPlanReminderSurfacePlacement: Equatable {
    case companion(CGRect)
    case toast(CGRect)

    var frame: CGRect {
        switch self {
        case let .companion(frame), let .toast(frame): frame
        }
    }
}

struct SelectedDayPlanReminderPointerContext {
    let pointer: CGPoint
    let visibleFrame: CGRect
}

struct SelectedDayPlanReminderInteractionSnapshot: Equatable {
    let phase: SelectedDayPlanReminderInteractionPhase
    let placement: SelectedDayPlanReminderSurfacePlacement?

    var showsActions: Bool {
        phase == .frozenAction
    }
}

/// Pure timing and pointer state for one foreground reminder delivery. The
/// coordinator supplies monotonic time and display geometry, keeping the
/// movement/freeze contract deterministic without recording pointer paths.
struct SelectedDayPlanReminderInteractionState {
    static let quickHeadsUpDuration: TimeInterval = 4
    static let stationaryDuration: TimeInterval = 1
    static let acquisitionTimeout: TimeInterval = 12
    static let actionResponseDuration: TimeInterval = 12

    private var phase: SelectedDayPlanReminderInteractionPhase = .hidden
    private var presentation: SelectedDayPlanReminderPresentation?
    private var transitionIdentifier: String?
    private var hasActiveAttempt = false
    private var attemptStartedAt: TimeInterval = 0
    private var lastMovementAt: TimeInterval = 0
    private var frozenAt: TimeInterval?
    private var lastPointer: CGPoint?
    private var lastVisibleFrame: CGRect?
    private var frozenPlacement: SelectedDayPlanReminderSurfacePlacement?

    mutating func advance(
        presentation: SelectedDayPlanReminderPresentation,
        transitionIdentifier: String?,
        pointer: CGPoint,
        visibleFrame: CGRect,
        now: TimeInterval
    ) -> SelectedDayPlanReminderInteractionSnapshot {
        guard presentation != .none else {
            reset()
            return snapshot(placement: nil)
        }

        if !hasActiveAttempt
            || self.presentation != presentation
            || self.transitionIdentifier != transitionIdentifier
        {
            beginAttempt(
                presentation: presentation,
                transitionIdentifier: transitionIdentifier,
                pointer: pointer,
                visibleFrame: visibleFrame,
                now: now
            )
        }

        switch phase {
        case .hidden:
            return snapshot(placement: nil)
        case .quickHeadsUp:
            guard now - attemptStartedAt < Self.quickHeadsUpDuration else {
                phase = .hidden
                return snapshot(placement: nil)
            }
            lastPointer = pointer
            lastVisibleFrame = visibleFrame
            return snapshot(placement: placement(
                pointer: pointer,
                visibleFrame: visibleFrame,
                companionSize: SelectedDayPlanReminderSurfaceLayout
                    .companionSize(for: presentation),
                toastSize: SelectedDayPlanReminderSurfaceLayout
                    .toastSize(for: presentation)
            ))
        case .trackingAction:
            if pointer != lastPointer || visibleFrame != lastVisibleFrame {
                lastPointer = pointer
                lastVisibleFrame = visibleFrame
                lastMovementAt = now
            }
            guard now - attemptStartedAt < Self.acquisitionTimeout else {
                phase = .hidden
                return snapshot(placement: nil)
            }
            if now - lastMovementAt >= Self.stationaryDuration {
                phase = .frozenAction
                frozenAt = now
                frozenPlacement = placement(
                    pointer: pointer,
                    visibleFrame: visibleFrame,
                    companionSize: SelectedDayPlanReminderSurfaceLayout
                        .expandedCompanionSize,
                    toastSize: SelectedDayPlanReminderSurfaceLayout
                        .expandedToastSize
                )
                return snapshot(placement: frozenPlacement)
            }
            return snapshot(placement: placement(
                pointer: pointer,
                visibleFrame: visibleFrame,
                companionSize: SelectedDayPlanReminderSurfaceLayout
                    .companionSize(for: presentation),
                toastSize: SelectedDayPlanReminderSurfaceLayout
                    .toastSize(for: presentation)
            ))
        case .frozenAction:
            if let frozenAt,
               now - frozenAt >= Self.actionResponseDuration
            {
                phase = .hidden
                frozenPlacement = nil
                return snapshot(placement: nil)
            }
            return snapshot(placement: frozenPlacement)
        }
    }

    mutating func reset() {
        phase = .hidden
        presentation = nil
        transitionIdentifier = nil
        hasActiveAttempt = false
        frozenAt = nil
        lastPointer = nil
        lastVisibleFrame = nil
        frozenPlacement = nil
    }

    func acceptsAction(
        presentation: SelectedDayPlanReminderPresentation,
        transitionIdentifier: String?,
        now: TimeInterval
    ) -> Bool {
        guard phase == .frozenAction,
              self.presentation == presentation,
              self.transitionIdentifier == transitionIdentifier,
              let frozenAt
        else {
            return false
        }
        return now - frozenAt < Self.actionResponseDuration
    }

    func isSuppressed(
        presentation: SelectedDayPlanReminderPresentation,
        transitionIdentifier: String?
    ) -> Bool {
        hasActiveAttempt
            && phase == .hidden
            && self.presentation == presentation
            && self.transitionIdentifier == transitionIdentifier
    }

    private mutating func beginAttempt(
        presentation: SelectedDayPlanReminderPresentation,
        transitionIdentifier: String?,
        pointer: CGPoint,
        visibleFrame: CGRect,
        now: TimeInterval
    ) {
        self.presentation = presentation
        self.transitionIdentifier = transitionIdentifier
        hasActiveAttempt = true
        attemptStartedAt = now
        lastMovementAt = now
        frozenAt = nil
        lastPointer = pointer
        lastVisibleFrame = visibleFrame
        frozenPlacement = nil
        phase = presentation == .headsUp ? .quickHeadsUp : .trackingAction
    }

    private func snapshot(
        placement: SelectedDayPlanReminderSurfacePlacement?
    ) -> SelectedDayPlanReminderInteractionSnapshot {
        SelectedDayPlanReminderInteractionSnapshot(
            phase: phase,
            placement: placement
        )
    }

    private func placement(
        pointer: CGPoint,
        visibleFrame: CGRect,
        companionSize: CGSize,
        toastSize: CGSize
    ) -> SelectedDayPlanReminderSurfacePlacement? {
        if let frame = SelectedDayPlanReminderSurfaceLayout.companionFrame(
            pointer: pointer,
            visibleFrame: visibleFrame,
            size: companionSize
        ) {
            return .companion(frame)
        }
        guard let frame = SelectedDayPlanReminderSurfaceLayout.toastFrame(
            pointer: pointer,
            visibleFrame: visibleFrame,
            size: toastSize
        ) else {
            return nil
        }
        return .toast(frame)
    }
}

enum SelectedDayPlanReminderSurfaceLayout {
    static let expandedCompanionSize = CGSize(width: 320, height: 144)
    static let expandedToastSize = CGSize(width: 300, height: 132)

    static func companionSize(
        for presentation: SelectedDayPlanReminderPresentation
    ) -> CGSize {
        switch presentation {
        case .headsUp, .actionPrompt, .finalActionPrompt:
            CGSize(width: 260, height: 76)
        case .none:
            .zero
        }
    }

    static func toastSize(
        for presentation: SelectedDayPlanReminderPresentation
    ) -> CGSize {
        switch presentation {
        case .headsUp, .actionPrompt, .finalActionPrompt:
            CGSize(width: 240, height: 68)
        case .none:
            .zero
        }
    }

    static func companionFrame(
        pointer: CGPoint,
        visibleFrame: CGRect,
        size: CGSize
    ) -> CGRect? {
        let visible = visibleFrame.insetBy(dx: 18, dy: 18)
        guard size.width <= visible.width, size.height <= visible.height else {
            return nil
        }
        let verticalGap: CGFloat = 12
        let centeredX = pointer.x - size.width / 2
        let clampedX = min(
            max(centeredX, visible.minX),
            visible.maxX - size.width
        )
        let candidates = [
            // Normal placement: compact and directly above the cursor.
            // Clamp only across the display edge; flip below when the card
            // cannot remain entirely above the pointer.
            CGPoint(x: clampedX, y: pointer.y + verticalGap),
            CGPoint(x: clampedX, y: pointer.y - size.height - verticalGap),
        ]
        let exclusion = CGRect(
            x: pointer.x - 12, y: pointer.y - 12, width: 24, height: 24
        )
        return candidates.lazy
            .map { CGRect(origin: $0, size: size) }
            .first { visible.contains($0) && !$0.intersects(exclusion) }
    }

    static func toastFrame(
        pointer: CGPoint,
        visibleFrame: CGRect,
        size: CGSize
    ) -> CGRect? {
        let visible = visibleFrame.insetBy(dx: 18, dy: 18)
        guard size.width <= visible.width, size.height <= visible.height else {
            return nil
        }
        let candidates = [
            CGPoint(x: visible.maxX - size.width, y: visible.minY),
            CGPoint(x: visible.minX, y: visible.minY),
            CGPoint(
                x: visible.maxX - size.width,
                y: visible.maxY - size.height
            ),
            CGPoint(x: visible.minX, y: visible.maxY - size.height),
        ]
        let exclusion = CGRect(
            x: pointer.x - 12, y: pointer.y - 12, width: 24, height: 24
        )
        return candidates.lazy
            .map { CGRect(origin: $0, size: size) }
            .first { !$0.intersects(exclusion) }
    }
}

@MainActor
final class SelectedDayPlanReminderPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class SelectedDayPlanReminderHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

@MainActor
enum SelectedDayPlanReminderPanelHost {
    static func makePanel(frame: CGRect) -> NSPanel {
        let panel = SelectedDayPlanReminderPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .transient,
            .ignoresCycle,
        ]
        panel.isFloatingPanel = true
        panel.isMovable = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.autorecalculatesKeyViewLoop = true
        panel.setAccessibilityLabel("Gentle Loop transition reminder")
        return panel
    }

    static func install(
        content: AnyView,
        in panel: NSPanel,
        frame: CGRect
    ) {
        let hostingView: SelectedDayPlanReminderHostingView
        if let installed = panel.contentView
            as? SelectedDayPlanReminderHostingView
        {
            installed.rootView = content
            hostingView = installed
        } else {
            hostingView = SelectedDayPlanReminderHostingView(
                rootView: content
            )
            panel.contentViewController = nil
            panel.contentView = hostingView
        }
        // AppKit may resize an NSPanel when its content is installed. Apply
        // the requested geometry after installation on every content update.
        panel.setFrame(frame, display: true)
        hostingView.frame = CGRect(
            origin: .zero,
            size: panel.contentView!.bounds.size
        )
        hostingView.autoresizingMask = [.width, .height]
        hostingView.layoutSubtreeIfNeeded()
    }

    static func configureInteraction(
        for phase: SelectedDayPlanReminderInteractionPhase,
        in panel: NSPanel
    ) {
        let acceptsInput = phase == .frozenAction
        panel.ignoresMouseEvents = !acceptsInput
        // SwiftUI controls in an NSHostingView do not opt into
        // needsPanelToBecomeKey. Keep the panel key-capable after a deliberate
        // click without stealing focus while it follows the pointer.
        panel.becomesKeyOnlyIfNeeded = false
    }
}

/// Non-activating, same-display reminder surfaces. The companion is primary;
/// the edge toast is a visual backup carrying the same explicit actions.
@MainActor
public final class SelectedDayPlanReminderPresentationCoordinator {
    private let reminder: SelectedDayPlanReminderCoordinator
    private let notificationFallback: SelectedDayPlanReminderNotificationFallback
    private let pointerContext: () -> SelectedDayPlanReminderPointerContext?
    private let monotonicClock: () -> TimeInterval
    private let foregroundDeliveryOverride:
        (() -> SelectedDayPlanReminderForegroundDeliveryOutcome)?
    private var companion: NSPanel?
    private var toast: NSPanel?
    private var foregroundSurface = SelectedDayPlanReminderForegroundSurfaceState()
    private var interactionState = SelectedDayPlanReminderInteractionState()
    private(set) var interactionSnapshot = SelectedDayPlanReminderInteractionSnapshot(
        phase: .hidden,
        placement: nil
    )
    private var timer: Timer?
    private var scheduledRefreshInterval: TimeInterval?
    private var isStarted = false

    static func refreshInterval(
        for phase: SelectedDayPlanReminderInteractionPhase
    ) -> TimeInterval {
        phase == .hidden ? 1 : 0.05
    }

    public convenience init(reminder: SelectedDayPlanReminderCoordinator) {
        self.init(
            reminder: reminder,
            notificationFallback: SelectedDayPlanReminderNotificationFallback(),
            pointerContext: Self.livePointerContext,
            monotonicClock: { ProcessInfo.processInfo.systemUptime }
        )
    }

    init(
        reminder: SelectedDayPlanReminderCoordinator,
        notificationFallback: SelectedDayPlanReminderNotificationFallback,
        pointerContext: @escaping () -> SelectedDayPlanReminderPointerContext?,
        monotonicClock: @escaping () -> TimeInterval,
        foregroundDeliveryOverride:
            (() -> SelectedDayPlanReminderForegroundDeliveryOutcome)? = nil
    ) {
        self.reminder = reminder
        self.notificationFallback = notificationFallback
        self.pointerContext = pointerContext
        self.monotonicClock = monotonicClock
        self.foregroundDeliveryOverride = foregroundDeliveryOverride
    }

    /// This owner is application-scoped, not attached to any content window:
    /// closing Schedule must not suppress a live selected-day reminder.
    public func start() {
        isStarted = true
        timer?.invalidate()
        timer = nil
        scheduledRefreshInterval = nil
        refresh()
        scheduleTimerIfNeeded()
    }

    private func scheduleTimerIfNeeded() {
        guard isStarted else { return }
        let interval = Self.refreshInterval(for: interactionSnapshot.phase)
        guard scheduledRefreshInterval != interval else { return }
        timer?.invalidate()
        scheduledRefreshInterval = interval
        let refreshTimer = Timer(
            timeInterval: interval,
            repeats: true
        ) { [weak self] _ in
            self?.enqueueRefreshFromTimer()
        }
        // Reminder movement and deadlines must keep advancing while AppKit is
        // tracking a menu or drag. Register explicitly for event tracking in
        // addition to the app's common run-loop modes.
        RunLoop.main.add(refreshTimer, forMode: .common)
        RunLoop.main.add(refreshTimer, forMode: .eventTracking)
        timer = refreshTimer
    }

    nonisolated func enqueueRefreshFromTimer() {
        Task { @MainActor [weak self] in
            guard let self, self.isStarted else { return }
            self.refresh()
            self.scheduleTimerIfNeeded()
        }
    }

    public func stop() {
        isStarted = false
        timer?.invalidate()
        timer = nil
        scheduledRefreshInterval = nil
        hide()
    }

    func refresh() {
        guard reminder.presentation != .none else {
            hide()
            return
        }
        let presentation = reminder.presentation
        let transitionIdentifier = reminder.transitionIdentifier
        guard let pointerContext = pointerContext() else {
            // There is no trustworthy foreground surface. The app deliberately
            // does not claim a companion delivery in this state; the system
            // notification fallback is owned by the reminder delivery layer.
            interactionSnapshot = SelectedDayPlanReminderInteractionSnapshot(
                phase: .hidden,
                placement: nil
            )
            hideForegroundSurfaces()
            if interactionState.isSuppressed(
                presentation: presentation,
                transitionIdentifier: transitionIdentifier
            ) {
                return
            }
            if let transitionIdentifier {
                notificationFallback.deliverIfNeeded(
                    presentation,
                    transitionIdentifier: transitionIdentifier
                )
            }
            return
        }
        let previousSnapshot = interactionSnapshot
        let snapshot = interactionState.advance(
            presentation: presentation,
            transitionIdentifier: transitionIdentifier,
            pointer: pointerContext.pointer,
            visibleFrame: pointerContext.visibleFrame,
            now: monotonicClock()
        )
        interactionSnapshot = snapshot
        guard let placement = snapshot.placement else {
            hideForegroundSurfaces()
            if snapshot.phase != .hidden, let transitionIdentifier {
                // An active attempt with no safe same-display geometry is a
                // genuine foreground delivery failure, not a no-response
                // timeout. Use the deduplicated system fallback.
                notificationFallback.deliverIfNeeded(
                    presentation,
                    transitionIdentifier: transitionIdentifier
                )
            }
            // A hidden snapshot is an intentional timeout. It must never be
            // promoted to a system notification.
            return
        }
        if snapshot.phase == .frozenAction,
           previousSnapshot == snapshot,
           foregroundSurface.active != nil
        {
            // Preserve both the panel frame and SwiftUI control tree between
            // mouse-down and mouse-up once the card becomes actionable.
            return
        }
        let isFinal = presentation == .finalActionPrompt
        let toastSize = snapshot.phase == .frozenAction
            ? SelectedDayPlanReminderSurfaceLayout.expandedToastSize
            : SelectedDayPlanReminderSurfaceLayout.toastSize(for: presentation)
        let companionFrame: CGRect?
        let toastFrame: CGRect?
        switch placement {
        case let .companion(frame):
            companionFrame = frame
            toastFrame = SelectedDayPlanReminderSurfaceLayout.toastFrame(
                pointer: pointerContext.pointer,
                visibleFrame: pointerContext.visibleFrame,
                size: toastSize
            )
        case let .toast(frame):
            companionFrame = nil
            toastFrame = frame
        }
        let respond: (SelectedDayPlanTransitionAction) -> Void = {
            [weak self] action in
            self?.respond(
                action,
                presentation: presentation,
                transitionIdentifier: transitionIdentifier
            )
        }
        let content = AnyView(ReminderSurfaceView(
            presentation: presentation,
            phase: snapshot.phase,
            finalReminder: isFinal,
            compact: false,
            action: respond
        ))
        let toastContent = AnyView(ReminderSurfaceView(
            presentation: presentation,
            phase: snapshot.phase,
            finalReminder: isFinal,
            compact: true,
            action: respond
        ))
        let foregroundDelivery = foregroundDeliveryOverride?()
            ?? deliverForeground(
                companionFrame: companionFrame,
                toastFrame: toastFrame,
                companionContent: content,
                toastContent: toastContent,
                phase: snapshot.phase
            )
        if foregroundDelivery.requiresSystemFallback {
            hideForegroundSurfaces()
            if let transitionIdentifier = reminder.transitionIdentifier {
                notificationFallback.deliverIfNeeded(
                    reminder.presentation,
                    transitionIdentifier: transitionIdentifier
                )
            }
        } else {
            // A successful foreground recovery replaces any prior fallback.
            // Preserve fallback ownership across failures so its own
            // transition/stage deduplication survives fast pointer polling.
            notificationFallback.clear()
        }
    }

    func hide() {
        interactionState.reset()
        interactionSnapshot = SelectedDayPlanReminderInteractionSnapshot(
            phase: .hidden,
            placement: nil
        )
        notificationFallback.clear()
        hideForegroundSurfaces()
    }

    private func hideForegroundSurfaces() {
        companion?.orderOut(nil)
        toast?.orderOut(nil)
        _ = foregroundSurface.hideAll()
    }

    private func respond(
        _ action: SelectedDayPlanTransitionAction,
        presentation: SelectedDayPlanReminderPresentation,
        transitionIdentifier: String?
    ) {
        guard reminder.presentation == presentation,
              reminder.transitionIdentifier == transitionIdentifier,
              interactionState.acceptsAction(
                  presentation: presentation,
                  transitionIdentifier: transitionIdentifier,
                  now: monotonicClock()
              )
        else {
            return
        }
        reminder.respond(action, matching: transitionIdentifier)
        refresh()
        scheduleTimerIfNeeded()
    }

    private func makePanel(frame: CGRect) -> NSPanel {
        SelectedDayPlanReminderPanelHost.makePanel(frame: frame)
    }

    private static func livePointerContext() -> SelectedDayPlanReminderPointerContext? {
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: {
            $0.frame.contains(pointer)
        }) else {
            return nil
        }
        return SelectedDayPlanReminderPointerContext(
            pointer: pointer,
            visibleFrame: screen.visibleFrame
        )
    }

    private func deliverForeground(
        companionFrame: CGRect?,
        toastFrame: CGRect?,
        companionContent: AnyView,
        toastContent: AnyView,
        phase: SelectedDayPlanReminderInteractionPhase
    ) -> SelectedDayPlanReminderForegroundDeliveryOutcome {
        let preferredSurface = SelectedDayPlanReminderForegroundSurface.preferred(
            companionFrame: companionFrame
        )
        // Always retire the previous surface before attempting its replacement.
        // The toast is a fallback, never a concurrent secondary panel.
        if let prior = foregroundSurface.replace(with: preferredSurface) {
            hide(prior)
        }
        hide(preferredSurface.inactiveSurface)
        if preferredSurface == .companion, let companionFrame {
            let panel = companion ?? makePanel(frame: companionFrame)
            companion = panel
            SelectedDayPlanReminderPanelHost.install(
                content: companionContent,
                in: panel,
                frame: companionFrame
            )
            SelectedDayPlanReminderPanelHost.configureInteraction(
                for: phase,
                in: panel
            )
            panel.orderFrontRegardless()
            if panel.isVisible {
                return SelectedDayPlanReminderForegroundDeliveryOutcome(
                    companionDelivered: true,
                    toastDelivered: false
                )
            }
            panel.orderOut(nil)
            _ = foregroundSurface.hideAll()
        }

        // A toast is the companion's visual fallback, not a second surface.
        // This also handles a later update whose larger companion no longer
        // has a pointer-safe frame on the current display.
        guard let toastFrame else {
            _ = foregroundSurface.hideAll()
            return SelectedDayPlanReminderForegroundDeliveryOutcome(
                companionDelivered: false,
                toastDelivered: false
            )
        }
        let panel = toast ?? makePanel(frame: toastFrame)
        toast = panel
        SelectedDayPlanReminderPanelHost.install(
            content: toastContent,
            in: panel,
            frame: toastFrame
        )
        SelectedDayPlanReminderPanelHost.configureInteraction(
            for: phase,
            in: panel
        )
        panel.orderFrontRegardless()
        let delivered = panel.isVisible
        if delivered {
            if let prior = foregroundSurface.replace(with: .toast) {
                hide(prior)
            }
        } else {
            _ = foregroundSurface.hideAll()
        }
        return SelectedDayPlanReminderForegroundDeliveryOutcome(
            companionDelivered: false,
            toastDelivered: delivered
        )
    }

    private func hide(_ surface: SelectedDayPlanReminderForegroundSurface) {
        switch surface {
        case .companion: companion?.orderOut(nil)
        case .toast: toast?.orderOut(nil)
        }
    }
}

struct ReminderSurfaceContent {
    let presentation: SelectedDayPlanReminderPresentation
    let phase: SelectedDayPlanReminderInteractionPhase

    var title: String {
        GentleLoopLocalization.string(titleKey)
    }

    var message: String {
        GentleLoopLocalization.string(messageKey)
    }

    var actions: [SelectedDayPlanTransitionAction] {
        guard phase == .frozenAction,
              presentation == .actionPrompt
                || presentation == .finalActionPrompt
        else {
            return []
        }
        return [.startNext, .skipNext, .continueCurrent]
    }

    var actionLabels: [String] {
        actions.map(actionLabel)
    }

    func actionLabel(
        _ action: SelectedDayPlanTransitionAction
    ) -> String {
        let key = switch action {
        case .startNext: "reminder.action.start_next"
        case .skipNext: "reminder.action.skip_next"
        case .continueCurrent: "reminder.action.continue"
        }
        return GentleLoopLocalization.string(key)
    }

    private var titleKey: String {
        switch presentation {
        case .headsUp: "reminder.heads_up.title"
        case .actionPrompt: "reminder.action.title"
        case .finalActionPrompt: "reminder.final.title"
        case .none: "reminder.empty"
        }
    }

    private var messageKey: String {
        if phase == .trackingAction {
            return "reminder.transition.pointer_tip"
        }
        return switch presentation {
        case .headsUp: "reminder.heads_up.message"
        case .actionPrompt: "reminder.action.message"
        case .finalActionPrompt: "reminder.final.message"
        case .none: "reminder.empty"
        }
    }
}

struct ReminderSurfaceView: View {
    let presentation: SelectedDayPlanReminderPresentation
    let phase: SelectedDayPlanReminderInteractionPhase
    let finalReminder: Bool
    let compact: Bool
    let action: (SelectedDayPlanTransitionAction) -> Void

    var content: ReminderSurfaceContent {
        ReminderSurfaceContent(
            presentation: presentation,
            phase: phase
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 7) {
            Text(content.title)
                .font(compact ? .headline : .headline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(content.message)
                .font(compact ? .caption2 : .caption)
                .foregroundStyle(.secondary)
                .lineLimit(compact ? 2 : 3)
            if !content.actions.isEmpty {
                HStack(spacing: 8) {
                    Button(content.actionLabel(.startNext)) {
                        action(.startNext)
                    }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("reminder.action.start_next")
                    Button(content.actionLabel(.skipNext)) {
                        action(.skipNext)
                    }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("reminder.action.skip_next")
                    if finalReminder {
                        Button(content.actionLabel(.continueCurrent)) {
                            action(.continueCurrent)
                        }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier(
                                "reminder.action.continue"
                            )
                    } else {
                        Button(content.actionLabel(.continueCurrent)) {
                            action(.continueCurrent)
                        }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier(
                                "reminder.action.continue"
                            )
                    }
                }
                .controlSize(compact ? .small : .regular)
                .accessibilityIdentifier("reminder.actions")
            }
        }
        .padding(compact ? 9 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .stroke(.secondary.opacity(0.28))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            "Gentle Loop \(content.title). \(content.message)"
        )
        .accessibilityIdentifier("reminder.surface")
    }
}
