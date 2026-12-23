import AppKit
import SwiftUI
import GentleLoopCore
import GentleLoopDesign

/// The two views a scheduled Rest window can show on its display.
@MainActor
struct ScheduledRestWindowContent {
    /// The escape session belongs to the window that owns the Escape key.
    let view: (_ isControlDisplay: Bool, _ escape: BreakPresentationEscapeSession) -> AnyView

    func surface(isControlDisplay: Bool) -> ScheduledRestDisplaySurface {
        .surface(isControlDisplay: isControlDisplay)
    }
}

/// A Rest screen that can change ahead of the Rest's record, so a boundary
/// does not wait for the durable write to be seen.
@MainActor
protocol ScheduledRestEarlyPresenting: AnyObject {
    /// Shows the Rest before its record exists: the countdown to `endsAt`,
    /// with the Rest's actions inert. `reconcile()` adopts the committed
    /// Rest's controls; `dismiss` takes the screen back when no record follows.
    func presentEarly(phaseID: UUID, endsAt: Date)
    /// Dismisses the Rest at its end, before the end is recorded, whichever
    /// mode it is in.
    func dismissEarly()
    /// Puts back a Rest dismissed by `dismissEarly` that turned out to go on,
    /// in the mode it was dismissed in, whatever is full screen by now.
    func restoreEarlyDismissed(phaseID: UUID)
}

/// The visible window follows a committed scheduled Rest. Its clock only
/// renders the countdown; the native producer owns all deadlines and actions.
///
/// The screen owns the Rest's presentation from entry to end: Off-screen (the
/// overlay) or On-screen (no overlay). It starts On-screen when another app
/// is full screen on any display, and either way can switch in both
/// directions without touching the execution or its records.
@MainActor @Observable
final class M3ScheduledRestScreen: BreakPresentationCoordinating, ScheduledRestPresentationTarget,
    ScheduledRestEarlyPresenting {
    @ObservationIgnored private weak var producer: M3NativeAskProducer?
    @ObservationIgnored private let timeZone: TimeZone
    @ObservationIgnored private let displaySelection: BreakDisplaySelection
    @ObservationIgnored private let fullScreen: any FullScreenAppDetecting
    @ObservationIgnored private let allDisplays: @MainActor () -> [BreakPresentationDisplay]
    @ObservationIgnored private let selectionEvidence: @MainActor () -> BreakPresentationSelectionEvidence
    @ObservationIgnored private let makeWindow:
        @MainActor (BreakPresentationDisplay, ScheduledRestWindowContent) -> any BreakPresentationWindowManaging
    @ObservationIgnored private let focusManager: () -> any BreakPresentationFocusManaging
    @ObservationIgnored private var phaseID: UUID?
    private(set) var controls: M3NativeAskRestControls?
    /// The planned end the countdown runs to while the Rest is shown ahead
    /// of its record; nil once the committed Rest's controls are adopted.
    private(set) var earlyEndsAt: Date?
    /// The Rest last dismissed at its end ahead of the record, and its mode
    /// then; forgotten by the next presentation or dismissal.
    @ObservationIgnored private var dismissedEarly: (id: UUID, mode: ScheduledRestPresentationMode)?
    private(set) var mode: ScheduledRestPresentationMode?
    /// Pushes the pending window changes to the window server now. A Rest
    /// shown ahead of its record is followed by the write on this same
    /// thread; without this the cover would only appear when that returns.
    @ObservationIgnored private var flushPresentation: @MainActor () -> Void = { CATransaction.flush() }
    /// The menu bar's stable control; set by the executor for each run.
    @ObservationIgnored weak var presentationController: ScheduledRestPresentationController? {
        didSet { publishMode() }
    }

    @ObservationIgnored private lazy var windows: any BreakPresentationCoordinating = BreakPresentationWindowCoordinator(
        displays: { [allDisplays, displaySelection] in
            BreakPresentationDisplayCatalog.select(allDisplays(), for: displaySelection)
        },
        selectionEvidence: { [selectionEvidence] in selectionEvidence() },
        makeWindow: { [weak self, makeWindow] display in
            makeWindow(display, ScheduledRestWindowContent { isControl, escape in
                self?.windowView(isControlDisplay: isControl, escape: escape) ?? AnyView(BreakPresentationCoverView())
            })
        },
        focusManager: focusManager()
    )

    convenience init(producer: M3NativeAskProducer, timeZone: TimeZone, displaySelection: BreakDisplaySelection) {
        self.init(producer: producer, timeZone: timeZone, displaySelection: displaySelection,
                  fullScreen: SystemFullScreenAppDetector(),
                  displays: { SystemBreakPresentationDisplays.current(selection: .allDisplays) },
                  selectionEvidence: { SystemBreakPresentationSelectionEvidence.current() },
                  makeWindow: Self.systemWindow,
                  focusManager: { SystemBreakPresentationFocusManager() })
    }

    private init(producer: M3NativeAskProducer, timeZone: TimeZone, displaySelection: BreakDisplaySelection,
                 fullScreen: any FullScreenAppDetecting,
                 displays: @escaping @MainActor () -> [BreakPresentationDisplay],
                 selectionEvidence: @escaping @MainActor () -> BreakPresentationSelectionEvidence,
                 makeWindow: @escaping @MainActor (BreakPresentationDisplay, ScheduledRestWindowContent)
                    -> any BreakPresentationWindowManaging,
                 focusManager: @escaping () -> any BreakPresentationFocusManaging) {
        self.producer = producer
        self.timeZone = timeZone
        self.displaySelection = displaySelection
        self.fullScreen = fullScreen
        self.allDisplays = displays
        self.selectionEvidence = selectionEvidence
        self.makeWindow = makeWindow
        self.focusManager = focusManager
    }

    #if DEBUG
    /// Replaces the whole window coordinator.
    convenience init(producer: M3NativeAskProducer, timeZone: TimeZone, displaySelection: BreakDisplaySelection,
                     windows: any BreakPresentationCoordinating,
                     fullScreen: any FullScreenAppDetecting = FixedFullScreenAppDetector.never) {
        self.init(producer: producer, timeZone: timeZone, displaySelection: displaySelection,
                  fullScreen: fullScreen, displays: { [] }, selectionEvidence: { .unavailable },
                  makeWindow: Self.systemWindow, focusManager: { SystemBreakPresentationFocusManager() })
        self.windows = windows
    }

    /// Keeps the real coordinator with injected displays, pointer and windows.
    convenience init(producer: M3NativeAskProducer, timeZone: TimeZone, displaySelection: BreakDisplaySelection,
                     fullScreen: any FullScreenAppDetecting,
                     displays: @escaping @MainActor () -> [BreakPresentationDisplay],
                     selectionEvidence: @escaping @MainActor () -> BreakPresentationSelectionEvidence,
                     makeWindow: @escaping @MainActor (BreakPresentationDisplay, ScheduledRestWindowContent)
                        -> any BreakPresentationWindowManaging,
                     focusManager: any BreakPresentationFocusManaging) {
        self.init(producer: producer, timeZone: timeZone, displaySelection: displaySelection,
                  fullScreen: fullScreen, displays: displays, selectionEvidence: selectionEvidence,
                  makeWindow: makeWindow, focusManager: { focusManager })
    }
    #endif

    private static func systemWindow(
        _ display: BreakPresentationDisplay, _ content: ScheduledRestWindowContent
    ) -> any BreakPresentationWindowManaging {
        let escape = BreakPresentationEscapeSession()
        return SystemBreakPresentationWindow(displayID: display.id, frame: display.frame, makeContent: { isControl in
            escape.update(isControlDisplay: isControl)
            return content.view(isControl, escape)
        }, onEmergencyEscape: { escape.handleEscape() })
    }

    private func windowView(isControlDisplay: Bool, escape: BreakPresentationEscapeSession) -> AnyView {
        switch ScheduledRestDisplaySurface.surface(isControlDisplay: isControlDisplay) {
        case .cover:
            return AnyView(BreakPresentationCoverView())
        case .fullContent:
            return AnyView(TimelineView(.periodic(from: .now, by: 1)) { [weak self] context in
                if let self, let visible = self.controls {
                    BreakPresentationView(
                        state: Self.viewState(visible, at: context.date, in: self.timeZone),
                        showsPrimaryControls: true,
                        send: { self.perform($0, using: visible) },
                        dismissPresentation: { self.hide(visible.token) },
                        escapeSession: escape
                    )
                } else if let self, let id = self.phaseID, let end = self.earlyEndsAt {
                    // Ahead of the record: the same screen, counting down to
                    // the planned end. An action reaches the Rest only once
                    // its controls are adopted, even before the next render.
                    BreakPresentationView(
                        state: Self.earlyViewState(phaseID: id, endsAt: end, at: context.date, in: self.timeZone),
                        showsPrimaryControls: true,
                        send: { action in if let adopted = self.controls { self.perform(action, using: adopted) } },
                        dismissPresentation: { if let adopted = self.controls { self.hide(adopted.token) } },
                        escapeSession: escape
                    )
                }
            })
        }
    }

    var presentedPhaseID: UUID? { phaseID }

    func present(phaseID id: UUID) {
        guard let current = currentControls(for: id) else { return }
        if phaseID == id {
            adopt(current)
            if mode == .offScreen { windows.reconcile() }
            return
        }
        if phaseID != nil { dismiss(restoreFocus: false) }
        phaseID = id
        controls = current
        if fullScreen.observe().isDetected {
            mode = .onScreen
        } else {
            showOverlay(id)
        }
        publishMode()
    }

    func presentOnScreen(phaseID id: UUID) {
        guard let current = currentControls(for: id) else { return }
        if phaseID == id {
            adopt(current)
            return
        }
        if phaseID != nil { dismiss(restoreFocus: false) }
        phaseID = id
        controls = current
        mode = .onScreen
        publishMode()
    }

    func presentEarly(phaseID id: UUID, endsAt: Date) {
        guard phaseID != id else { return }
        if phaseID != nil { dismiss(restoreFocus: false) }
        phaseID = id
        earlyEndsAt = endsAt
        if fullScreen.observe().isDetected {
            mode = .onScreen
        } else {
            showOverlay(id)
        }
        publishMode()
        flushPresentation()
    }

    /// A Rest in either mode leaves here: a cover closes, and an On-screen
    /// Rest's mode is withdrawn, which takes the menu bar switch away.
    func dismissEarly() {
        let dismissed = phaseID.flatMap { id in mode.map { (id: id, mode: $0) } }
        dismiss(restoreFocus: true)
        dismissedEarly = dismissed
        flushPresentation()
    }

    /// The remembered mode is restored as it was. Full screen is not looked
    /// at again: that decides how a Rest starts, and the person may have
    /// switched this one since.
    func restoreEarlyDismissed(phaseID id: UUID) {
        let dismissed = dismissedEarly
        dismissedEarly = nil
        guard let dismissed, dismissed.id == id else {
            present(phaseID: id)
            return
        }
        switch dismissed.mode {
        case .onScreen:
            presentOnScreen(phaseID: id)
        case .offScreen:
            guard phaseID != id, let current = currentControls(for: id) else { return }
            if phaseID != nil { dismiss(restoreFocus: false) }
            phaseID = id
            controls = current
            showOverlay(id)
            publishMode()
        }
    }

    func reconcile() {
        guard let id = phaseID else { return }
        guard let current = currentControls(for: id) else {
            dismiss(restoreFocus: false)
            return
        }
        adopt(current)
    }

    private func adopt(_ current: M3NativeAskRestControls) {
        if controls != current { controls = current }
        if earlyEndsAt != nil { earlyEndsAt = nil }
    }

    func displayConfigurationChanged() {
        guard phaseID != nil, mode == .offScreen else { return }
        windows.reconcile()
        if windows.presentedPhaseID == nil {
            mode = .onScreen
            publishMode()
        }
    }

    func dismiss(restoreFocus: Bool) {
        windows.dismiss(restoreFocus: restoreFocus)
        phaseID = nil
        controls = nil
        earlyEndsAt = nil
        dismissedEarly = nil
        mode = nil
        publishMode()
    }

    /// Switches the Rest in progress between Off-screen and On-screen.
    /// Presentation only: no producer action, no record.
    func setRestPresentation(_ target: ScheduledRestPresentationMode) {
        guard let id = phaseID, mode != target else { return }
        guard let current = currentControls(for: id) else {
            dismiss(restoreFocus: false)
            return
        }
        adopt(current)
        switch target {
        case .onScreen:
            windows.dismiss(restoreFocus: true)
            mode = .onScreen
        case .offScreen:
            showOverlay(id)
        }
        publishMode()
    }

    static func viewState(_ controls: M3NativeAskRestControls, at now: Date, in zone: TimeZone) -> BreakPresentationViewState {
        BreakPresentationViewState(phaseID: controls.token.executionID,
            remainingSeconds: Int(max(0, ceil(controls.numbers.effectiveEndAt.timeIntervalSince(now)))),
            guidance: .lookFartherAway,
            extensionOptionsMinutes: [1, 5].filter { controls.availableSeconds.contains($0 * 60) },
            isExtended: controls.numbers.totalSeconds > 0,
            ambientSnapshot: AmbientSnapshotResolver.resolve(at: now, timeZone: zone))
    }

    /// The Rest before its record: no extension is offered until the
    /// committed Rest says which are available.
    static func earlyViewState(phaseID: UUID, endsAt: Date, at now: Date, in zone: TimeZone) -> BreakPresentationViewState {
        BreakPresentationViewState(phaseID: phaseID,
            remainingSeconds: Int(max(0, ceil(endsAt.timeIntervalSince(now)))),
            guidance: .lookFartherAway, extensionOptionsMinutes: [], isExtended: false,
            ambientSnapshot: AmbientSnapshotResolver.resolve(at: now, timeZone: zone))
    }

    private func showOverlay(_ id: UUID) {
        windows.present(phaseID: id)
        // No display to show it on: the Rest continues On-screen.
        mode = windows.presentedPhaseID == id ? .offScreen : .onScreen
    }

    private func currentControls(for id: UUID) -> M3NativeAskRestControls? {
        guard let current = try? producer?.askRestControls(), current.token.executionID == id else { return nil }
        return current
    }

    private func publishMode() {
        presentationController?.publish(mode, from: self)
    }

    #if DEBUG
    func setFlushPresentationForTesting(_ flush: @escaping @MainActor () -> Void) { flushPresentation = flush }
    #endif

    private func hide(_ token: M3NativeAskRestToken) {
        guard controls?.token == token, phaseID == token.executionID else { return }
        setRestPresentation(.onScreen)
    }

    private func perform(_ action: AppAction, using shown: M3NativeAskRestControls) {
        guard let producer, controls?.token == shown.token, phaseID == shown.token.executionID else { return }
        do {
            switch action {
            case .startFocus:
                try producer.restAction(.focusNow(token: shown.token))
            case let .extendRest(seconds) where seconds == 60 || seconds == 300:
                guard shown.availableSeconds.contains(Int(seconds)) else { return }
                try producer.restAction(.extend(token: shown.token, seconds: Int(seconds)))
            default: return
            }
        } catch {
            reconcile()
        }
    }
}
