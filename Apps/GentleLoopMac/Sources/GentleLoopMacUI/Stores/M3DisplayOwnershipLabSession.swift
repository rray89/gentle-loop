#if DEBUG
import CoreGraphics
import Foundation
import Observation
import GentleLoopDesign

/// Pure injected displays/windows: no repository, clock, monitor, native window,
/// screen query, sound, application activation, or production-store connection.
@MainActor @Observable
final class M3DisplayOwnershipLabSession {
    enum Example: String, CaseIterable {
        case pointerSecondary = "Pointer on secondary"
        case frontmostFallback = "Frontmost fallback"
        case primaryFallback = "Primary fallback"
    }

    private(set) var windows: [M3DisplayOwnershipLabWindow] = []
    private(set) var phaseID: UUID?
    private(set) var evidenceSampleCount = 0
    private(set) var pointerSummary = "Unavailable"
    private(set) var example: Example?
    private(set) var unavailableCount = 0
    private var displays: [BreakPresentationDisplay] = []
    private var evidence = BreakPresentationSelectionEvidence.unavailable
    @ObservationIgnored private lazy var coordinator = BreakPresentationWindowCoordinator(
        displays: { [unowned self] in displays },
        selectionEvidence: { [unowned self] in
            evidenceSampleCount += 1
            return evidence
        },
        makeWindow: { [unowned self] display in
            let host = M3DisplayOwnershipLabWindow(displayID: display.id)
            windows.append(host)
            return host
        },
        focusManager: M3DisplayOwnershipLabFocus(),
        onPresentationUnavailable: { [unowned self] in unavailableCount += 1 }
    )

    var openWindows: [M3DisplayOwnershipLabWindow] { windows.filter { !$0.isClosed } }
    var controlWindow: M3DisplayOwnershipLabWindow? { openWindows.first { $0.isControlDisplay } }
    var secondaryWindow: M3DisplayOwnershipLabWindow? { openWindows.first { !$0.isControlDisplay } }
    var closedCardCount: Int { windows.filter { $0.isClosed && $0.escapeSession.showsConfirmationCard }.count }

    func load(_ example: Example) {
        close()
        windows = []
        evidenceSampleCount = 0
        unavailableCount = 0
        self.example = example
        displays = [Self.display(1, primary: true), Self.display(2)]
        switch example {
        case .pointerSecondary:
            evidence = .init(pointerLocation: CGPoint(x: 1_200, y: 300), frontmostWindowDisplayID: 1)
            pointerSummary = "Display 2"
        case .frontmostFallback:
            evidence = .init(pointerLocation: nil, frontmostWindowDisplayID: 2)
            pointerSummary = "Unavailable · injected frontmost window on display 2"
        case .primaryFallback:
            evidence = .unavailable
            pointerSummary = "Unavailable · frontmost window also unavailable"
        }
        startNextRest()
    }

    func movePointerToPrimary() {
        evidence = .init(pointerLocation: CGPoint(x: 300, y: 300), frontmostWindowDisplayID: 1)
        pointerSummary = "Display 1"
        // No reconcile is needed for pointer movement. Even an explicit
        // refresh of the same Rest must retain the surviving owner.
        if let phaseID { coordinator.present(phaseID: phaseID) }
    }

    func addDisplay() {
        guard !displays.contains(where: { $0.id == 3 }) else { return }
        displays.append(Self.display(3))
        coordinator.reconcile()
    }

    func removeControlDisplay() {
        guard let id = controlWindow?.displayID else { return }
        displays.removeAll { $0.id == id }
        let survivor = displays.first
        evidence = .init(pointerLocation: survivor.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) },
                         frontmostWindowDisplayID: nil)
        pointerSummary = survivor.map { "Display \($0.id)" } ?? "Unavailable"
        coordinator.reconcile()
        phaseID = coordinator.presentedPhaseID
    }

    func sendEscape(toDisplayID id: UInt32) {
        openWindows.first { $0.displayID == id }?.escapeSession.handleEscape()
    }

    func startNextRest() {
        let id = UUID()
        coordinator.present(phaseID: id)
        phaseID = coordinator.presentedPhaseID
    }

    func close() {
        coordinator.dismiss(restoreFocus: false)
        phaseID = nil
        example = nil
    }

    func viewState() -> BreakPresentationViewState? {
        guard let phaseID else { return nil }
        return BreakPresentationViewState(
            phaseID: phaseID, remainingSeconds: 179, guidance: .lookFartherAway,
            extensionOptionsMinutes: [1, 5], isExtended: false,
            ambientSnapshot: AmbientSnapshotResolver.resolve(
                at: Date(timeIntervalSince1970: 20_000), timeZone: TimeZone(secondsFromGMT: 0)!
            )
        )
    }

    private static func display(_ id: UInt32, primary: Bool = false) -> BreakPresentationDisplay {
        .init(id: id, frame: CGRect(x: CGFloat(id - 1) * 1_000, y: 0, width: 1_000, height: 700), isPrimary: primary)
    }
}

@MainActor @Observable
final class M3DisplayOwnershipLabWindow: BreakPresentationWindowManaging, Identifiable {
    let displayID: UInt32
    let id = UUID()
    let escapeSession = BreakPresentationEscapeSession()
    private(set) var isControlDisplay = false
    private(set) var isClosed = false
    private(set) var frame = CGRect.zero

    init(displayID: UInt32) { self.displayID = displayID }
    func update(frame: CGRect, isControlDisplay: Bool) {
        self.frame = frame
        self.isControlDisplay = isControlDisplay
        escapeSession.update(isControlDisplay: isControlDisplay)
    }
    func orderFront(makeKey: Bool) {} // Deliberately no native window/focus.
    func relinquishControl() {
        isControlDisplay = false
        escapeSession.update(isControlDisplay: false)
    }
    func closeAndRelease() { isClosed = true }
}

@MainActor
private final class M3DisplayOwnershipLabFocus: BreakPresentationFocusManaging {
    func capturePriorApplication() {}
    func activatePresentation() {}
    func restorePriorApplicationIfAppropriate() {}
}
#endif
