import Observation
import SwiftUI

enum BreakPresentationAccessibilityOrder {
    static let phase = 50.0
    static let remaining = 40.0
    static let guidance = 30.0
    static let extended = 25.0
    static let controls = 20.0
}

enum BreakPresentationPresentation {
    static func remainingTime(seconds: Int) -> String {
        let clamped = max(0, seconds)
        return String(
            format: "%d:%02d",
            clamped / 60,
            clamped % 60
        )
    }
}

/// Overlay-level intents the M3 rest surface can express. Keeping these
/// separate from `AppAction` makes the presentation seam testable without
/// widening runtime authority.
enum BreakPresentationControlAction: Equatable, Hashable, Sendable {
    case focusNow
    case extendRest(minutes: Int)
    case switchToOnScreenRest
}

/// Where a presentation action lands. `.dismissPresentation` only removes
/// the overlay; it never mutates the active Rest occurrence.
enum BreakPresentationRoute: Equatable, Hashable, Sendable {
    case send(AppAction)
    case dismissPresentation
}

/// The narrow bridge between the overlay and today's runtime.
///
/// `Focus Now` replaces the active Rest with a manual Focus in one persisted
/// transition. It is intentionally different from merely ending the Rest.
struct BreakPresentationActionBridge: Equatable, Sendable {
    init() {}

    func route(
        _ action: BreakPresentationControlAction
    ) -> BreakPresentationRoute {
        switch action {
        case .focusNow:
            return .send(.startFocus)
        case let .extendRest(minutes):
            return .send(.extendRest(by: TimeInterval(minutes * 60)))
        case .switchToOnScreenRest:
            return .dismissPresentation
        }
    }
}

/// The ordinary production overlay offers exactly Focus Now, legal +1/+5
/// extensions, and Switch to On-screen Rest. Store extension options outside
/// {1, 5} remain legal but are not overlay controls.
enum BreakPresentationControls {
    static let extensionMinutes = [1, 5]

    static func availableActions(
        for state: BreakPresentationViewState
    ) -> [BreakPresentationControlAction] {
        var actions: [BreakPresentationControlAction] = [
            .focusNow,
        ]
        for minutes in extensionMinutes
        where state.extensionOptionsMinutes.contains(minutes) {
            actions.append(.extendRest(minutes: minutes))
        }
        actions.append(.switchToOnScreenRest)
        return actions
    }
}

/// The explicit primary/control vs quieter secondary hierarchy for one
/// display of a presented Rest.
enum BreakPresentationDisplayRole: Equatable, Hashable, Sendable {
    case primaryControls
    case primaryDetached
    case secondary
    case secondaryDetached

    var showsProductionControls: Bool {
        self == .primaryControls
    }

    var showsEscapeConfirmationCard: Bool {
        self == .primaryControls
    }

    var showsEndControl: Bool {
        self == .primaryDetached || self == .secondaryDetached
    }

    var usesPrimaryEndStyle: Bool {
        self == .primaryDetached
    }

    var showsSecondaryHint: Bool {
        self == .secondary
    }
}

enum BreakPresentationDisplayPolicy {
    /// Only the control display on an ordinary production Rest may expose
    /// complete controls or confirmation UI. A detached preview is end-only on
    /// every display.
    static func role(
        isControlDisplay: Bool,
        state: BreakPresentationViewState
    ) -> BreakPresentationDisplayRole {
        let isDetached = state.isBreakPreview
        if isControlDisplay {
            return isDetached ? .primaryDetached : .primaryControls
        }
        return isDetached ? .secondaryDetached : .secondary
    }
}

enum BreakPresentationModalPolicy {
    static func backgroundAllowsInteraction(
        confirmationIsPresented: Bool
    ) -> Bool {
        !confirmationIsPresented
    }

    static func backgroundIsAccessibilityHidden(
        confirmationIsPresented: Bool
    ) -> Bool {
        confirmationIsPresented
    }

    static func focusesConfirmationCard(
        confirmationIsPresented: Bool
    ) -> Bool {
        confirmationIsPresented
    }
}

/// Per-window Escape state shared by the hosting window and its SwiftUI
/// content. The window owns the Escape key event; this session owns the
/// confirmation-card state machine.
@MainActor
@Observable
final class BreakPresentationEscapeSession {
    private(set) var showsConfirmationCard = false
    private(set) var isControlDisplay = false

    init() {}

    /// The hosting window rebuilds content whenever the control display
    /// changes (hot plug or promotion). Card state must not leak onto a
    /// display that is no longer the control surface.
    func update(isControlDisplay: Bool) {
        self.isControlDisplay = isControlDisplay
        if !isControlDisplay {
            showsConfirmationCard = false
        }
    }

    /// First Escape requests the card; Escape while the card is open cancels
    /// it. Secondary displays never respond to Escape.
    func handleEscape() {
        guard isControlDisplay else {
            return
        }
        showsConfirmationCard.toggle()
    }

    func cancelConfirmation() {
        showsConfirmationCard = false
    }
}

private struct BreakSystemUIInsetsKey: EnvironmentKey {
    static let defaultValue = EdgeInsets()
}

extension EnvironmentValues {
    /// The edges of the display that the menu bar and the Dock cover. The break
    /// window sits below both, so a control placed there could not be clicked.
    var breakSystemUIInsets: EdgeInsets {
        get { self[BreakSystemUIInsetsKey.self] }
        set { self[BreakSystemUIInsetsKey.self] = newValue }
    }
}

public struct BreakPresentationView: View {
    private enum FocusTarget: Hashable {
        case production(BreakPresentationControlAction)
        case confirmationCancel
        case confirmationConfirm
    }

    private let state: BreakPresentationViewState
    private let showsPrimaryControls: Bool
    private let send: (AppAction) -> Void
    private let dismissPresentation: () -> Void
    private let escapeSession: BreakPresentationEscapeSession?
    private let actionBridge: BreakPresentationActionBridge
    private let controlFocusChanged: ((Bool) -> Void)?
    private let usesConfirmationCancelShortcut: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency)
    private var systemReduceTransparency
    @Environment(\.gentleLoopReduceTransparencyOverride)
    private var reduceTransparencyOverride
    @Environment(\.breakSystemUIInsets) private var systemUIInsets
    @ScaledMetric(relativeTo: .largeTitle)
    private var countdownSize: CGFloat = 72
    @AccessibilityFocusState
    private var escapeCardHasAccessibilityFocus: Bool
    @FocusState
    private var focusedControl: FocusTarget?

    public init(
        state: BreakPresentationViewState,
        showsPrimaryControls: Bool,
        send: @escaping (AppAction) -> Void
    ) {
        self.init(
            state: state,
            showsPrimaryControls: showsPrimaryControls,
            send: send,
            dismissPresentation: {},
            escapeSession: nil
        )
    }

    init(
        state: BreakPresentationViewState,
        showsPrimaryControls: Bool,
        send: @escaping (AppAction) -> Void,
        dismissPresentation: @escaping () -> Void,
        escapeSession: BreakPresentationEscapeSession?,
        controlFocusChanged: ((Bool) -> Void)? = nil,
        usesConfirmationCancelShortcut: Bool = true,
        actionBridge: BreakPresentationActionBridge =
            BreakPresentationActionBridge()
    ) {
        self.state = state
        self.showsPrimaryControls = showsPrimaryControls
        self.send = send
        self.dismissPresentation = dismissPresentation
        self.escapeSession = escapeSession
        self.controlFocusChanged = controlFocusChanged
        self.usesConfirmationCancelShortcut = usesConfirmationCancelShortcut
        self.actionBridge = actionBridge
    }

    public var body: some View {
        ZStack {
            DaylightCurrentSceneView(
                snapshot: state.ambientSnapshot,
                animated: true
            )

            content
                .padding(systemUIInsets)
                .disabled(
                    !BreakPresentationModalPolicy
                        .backgroundAllowsInteraction(
                            confirmationIsPresented: showsEscapeCard
                        )
                )
                .allowsHitTesting(
                    BreakPresentationModalPolicy
                        .backgroundAllowsInteraction(
                            confirmationIsPresented: showsEscapeCard
                        )
                )
                .accessibilityHidden(
                    BreakPresentationModalPolicy
                        .backgroundIsAccessibilityHidden(
                            confirmationIsPresented: showsEscapeCard
                        )
                )

            if showsEscapeCard {
                escapeConfirmationOverlay
            }
        }
        .ignoresSafeArea()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            state.isBreakPreview
                ? L10n.string("break.preview.accessibility")
                : L10n.string("break.accessibility")
        )
        .accessibilityIdentifier(AccessibilityID.breakRoot)
        .onChange(of: showsEscapeCard, initial: true) {
            _, isPresented in
            escapeCardHasAccessibilityFocus =
                BreakPresentationModalPolicy.focusesConfirmationCard(
                    confirmationIsPresented: isPresented
                )
            if isPresented && controlFocusChanged != nil {
                focusedControl = .confirmationCancel
            }
        }
        .onChange(of: focusedControl, initial: true) { _, control in
            controlFocusChanged?(control != nil)
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 36)

            VStack(spacing: 14) {
                Text(phaseTitle)
                    .font(.title2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(
                        AccessibilityID.breakPhase
                    )
                    .accessibilitySortPriority(
                        BreakPresentationAccessibilityOrder.phase
                    )

                Text(
                    BreakPresentationPresentation.remainingTime(
                        seconds: state.remainingSeconds
                    )
                )
                .font(.system(
                    size: countdownSize,
                    weight: .ultraLight,
                    design: .rounded
                ))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .accessibilityLabel(
                    L10n.accessibilityRemainingMinutes(
                        phaseKey: "phase.rest",
                        minutes: max(
                            0,
                            (state.remainingSeconds + 59) / 60
                        )
                    )
                )
                .accessibilityIdentifier(
                    AccessibilityID.breakRemaining
                )
                .accessibilitySortPriority(
                    BreakPresentationAccessibilityOrder.remaining
                )

                Text(guidance)
                    .font(.title3.weight(.regular))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier(
                        AccessibilityID.breakGuidance
                    )
                    .accessibilitySortPriority(
                        BreakPresentationAccessibilityOrder.guidance
                    )

                if state.isBreakPreview {
                    Text(L10n.string("break.preview.notice"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if state.isExtended {
                    Text(L10n.string("break.extended"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier(
                            AccessibilityID.breakExtended
                        )
                        .accessibilitySortPriority(
                            BreakPresentationAccessibilityOrder.extended
                        )
                }
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 28)
            .background(
                controlSurface,
                in: RoundedRectangle(
                    cornerRadius: 24,
                    style: .continuous
                )
            )

            Spacer(minLength: 28)

            controls
                .padding(.bottom, 46)
        }
        .frame(maxWidth: 720)
        .padding(.horizontal, 30)
    }

    private var guidance: String {
        switch state.guidance {
        case .lookFartherAway:
            L10n.string("break.guidance.look_farther")
        case .standAndReset:
            L10n.string("break.guidance.stand_reset")
        }
    }

    private var phaseTitle: String {
        if state.isBreakPreview {
            return L10n.string("break.preview.phase")
        }
        return L10n.string("break.phase")
    }

    private var endTitle: String {
        state.isBreakPreview
            ? L10n.string("break.preview.end")
            : L10n.string("control.end_rest")
    }

    private var role: BreakPresentationDisplayRole {
        BreakPresentationDisplayPolicy.role(
            isControlDisplay: showsPrimaryControls,
            state: state
        )
    }

    private var showsEscapeCard: Bool {
        role.showsEscapeConfirmationCard
            && escapeSession?.showsConfirmationCard == true
    }

    @ViewBuilder
    private var controls: some View {
        switch role {
        case .primaryControls:
            productionControls
        case .primaryDetached:
            primaryDetachedControls
        case .secondary:
            secondaryHint
        case .secondaryDetached:
            secondaryDetachedControls
        }
    }

    @ViewBuilder
    private var productionControls: some View {
        VStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    productionButtons
                }
                VStack(spacing: 10) {
                    productionButtons
                }
            }
            Text(L10n.string("break.escape_options_hint"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var productionButtons: some View {
        ForEach(
            BreakPresentationControls.availableActions(for: state),
            id: \.self
        ) { action in
            productionControlButton(action)
        }
    }

    @ViewBuilder
    private func productionControlButton(
        _ action: BreakPresentationControlAction
    ) -> some View {
        let button = Button(actionTitle(action)) {
            perform(action)
        }
        .accessibilityIdentifier(accessibilityID(for: action))
        .accessibilitySortPriority(
            BreakPresentationAccessibilityOrder.controls
        )

        switch action {
        case .focusNow:
            if controlFocusChanged != nil {
                button
                    .buttonStyle(DaylightPrimaryButtonStyle())
                    .focused($focusedControl, equals: .production(action))
            } else {
                button.buttonStyle(DaylightPrimaryButtonStyle())
            }
        default:
            if controlFocusChanged != nil {
                button
                    .buttonStyle(.bordered)
                    .focused($focusedControl, equals: .production(action))
            } else {
                button.buttonStyle(.bordered)
            }
        }
    }

    @ViewBuilder
    private var primaryDetachedControls: some View {
        Button(endTitle) {
            send(.endCurrentPhase)
        }
        .buttonStyle(DaylightPrimaryButtonStyle())
        .keyboardShortcut(.cancelAction)
        .accessibilityIdentifier(AccessibilityID.breakEnd)
        .accessibilitySortPriority(
            BreakPresentationAccessibilityOrder.controls
        )
    }

    @ViewBuilder
    private var secondaryHint: some View {
        Text(L10n.string("break.secondary.hint"))
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .accessibilityIdentifier(AccessibilityID.breakSecondaryHint)
            .padding(.horizontal, 24)
    }

    @ViewBuilder
    private var secondaryDetachedControls: some View {
        VStack(spacing: 9) {
            Button(endTitle) {
                send(.endCurrentPhase)
            }
            .buttonStyle(.bordered)
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier(
                AccessibilityID.breakEmergencyEnd
            )
            .accessibilitySortPriority(
                BreakPresentationAccessibilityOrder.controls
            )

            Text(L10n.string("break.escape_hint"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var escapeConfirmationOverlay: some View {
        ZStack {
            Color.black.opacity(0.16)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 14) {
                Text(L10n.string("break.escape_card.title"))
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)

                Text(L10n.string("break.escape_card.detail"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 12) {
                    confirmationCancelButton
                    confirmationConfirmButton
                }
            }
            .padding(22)
            .frame(maxWidth: 430)
            .background(
                controlSurface,
                in: RoundedRectangle(
                    cornerRadius: 20,
                    style: .continuous
                )
            )
            .padding(.horizontal, 30)
        }
        .transition(.opacity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            L10n.string("break.escape_card.accessibility")
        )
        .accessibilityIdentifier(AccessibilityID.breakEscapeCard)
        .accessibilityFocused($escapeCardHasAccessibilityFocus)
    }

    @ViewBuilder
    private var confirmationCancelButton: some View {
        let button = Button(L10n.string("break.escape_card.cancel")) {
            escapeSession?.cancelConfirmation()
        }
        .buttonStyle(.bordered)
        .keyboardShortcut(
            usesConfirmationCancelShortcut ? .cancelAction : nil
        )
        .accessibilityIdentifier(AccessibilityID.breakEscapeCardCancel)
        .accessibilitySortPriority(
            BreakPresentationAccessibilityOrder.controls + 1
        )
        if controlFocusChanged != nil {
            button.focused($focusedControl, equals: .confirmationCancel)
        } else {
            button
        }
    }

    @ViewBuilder
    private var confirmationConfirmButton: some View {
        let button = Button(L10n.string("break.escape_card.confirm")) {
            perform(.switchToOnScreenRest)
        }
        .buttonStyle(DaylightPrimaryButtonStyle())
        .accessibilityIdentifier(AccessibilityID.breakEscapeCardConfirm)
        .accessibilitySortPriority(
            BreakPresentationAccessibilityOrder.controls + 1
        )
        if controlFocusChanged != nil {
            button.focused($focusedControl, equals: .confirmationConfirm)
        } else {
            button
        }
    }

    private func perform(_ action: BreakPresentationControlAction) {
        switch actionBridge.route(action) {
        case let .send(appAction):
            send(appAction)
        case .dismissPresentation:
            escapeSession?.cancelConfirmation()
            dismissPresentation()
        }
    }

    private func actionTitle(
        _ action: BreakPresentationControlAction
    ) -> String {
        switch action {
        case .focusNow:
            L10n.string("break.control.focus_now")
        case .extendRest(minutes: 1):
            L10n.string("break.control.extend_1_minute")
        case .extendRest(minutes: 5):
            L10n.string("break.control.extend_5_minutes")
        case let .extendRest(minutes):
            L10n.format(
                "control.extend_minutes",
                arguments: [minutes]
            )
        case .switchToOnScreenRest:
            L10n.string("break.control.switch_on_screen")
        }
    }

    private func accessibilityID(
        for action: BreakPresentationControlAction
    ) -> String {
        switch action {
        case .focusNow:
            AccessibilityID.breakFocusNow
        case let .extendRest(minutes):
            AccessibilityID.breakExtendMinutes(minutes)
        case .switchToOnScreenRest:
            AccessibilityID.breakSwitchOnScreen
        }
    }

    private var reduceTransparency: Bool {
        reduceTransparencyOverride ?? systemReduceTransparency
    }

    private var controlSurface: AnyShapeStyle {
        if reduceTransparency {
            AnyShapeStyle(
                DaylightColor.surface(colorScheme: colorScheme)
            )
        } else {
            AnyShapeStyle(.regularMaterial)
        }
    }
}

public struct LiveBreakPresentationView: View {
    let store: GentleLoopAppStore
    let showsPrimaryControls: Bool
    let escapeSession: BreakPresentationEscapeSession?

    public init(
        store: GentleLoopAppStore,
        showsPrimaryControls: Bool
    ) {
        self.init(
            store: store,
            showsPrimaryControls: showsPrimaryControls,
            escapeSession: nil
        )
    }

    init(
        store: GentleLoopAppStore,
        showsPrimaryControls: Bool,
        escapeSession: BreakPresentationEscapeSession?
    ) {
        self.store = store
        self.showsPrimaryControls = showsPrimaryControls
        self.escapeSession = escapeSession
    }

    public var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            if let state = store.breakPresentation() {
                BreakPresentationView(
                    state: state,
                    showsPrimaryControls: showsPrimaryControls,
                    send: send,
                    dismissPresentation: {
                        store.dismissBreakPresentation()
                    },
                    escapeSession: escapeSession
                )
            } else {
                Color.clear
            }
        }
    }

    private func send(_ action: AppAction) {
        Task { @MainActor in
            _ = await store.send(action)
        }
    }
}
