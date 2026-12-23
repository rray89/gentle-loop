import CoreGraphics
import Foundation

struct BreakPresentationDisplay: Equatable, Sendable {
    let id: UInt32
    let frame: CGRect
    let isPrimary: Bool
}

struct BreakPresentationDisplayCandidate: Equatable, Sendable {
    let id: UInt32
    let frame: CGRect
    let isPrimary: Bool
    let mirrorsDisplayID: UInt32?
}

enum BreakPresentationDisplayCatalog {
    static func logicalDisplays(
        from candidates: [BreakPresentationDisplayCandidate]
    ) -> [BreakPresentationDisplay] {
        var seen = Set<UInt32>()
        return candidates.compactMap { candidate in
            guard
                candidate.mirrorsDisplayID == nil,
                seen.insert(candidate.id).inserted
            else {
                return nil
            }
            return BreakPresentationDisplay(
                id: candidate.id,
                frame: candidate.frame,
                isPrimary: candidate.isPrimary
            )
        }
    }

    static func select(
        _ displays: [BreakPresentationDisplay],
        for selection: BreakDisplaySelection
    ) -> [BreakPresentationDisplay] {
        switch selection {
        case .allDisplays:
            displays
        case .mainDisplay:
            if let primary = displays.first(where: \.isPrimary) {
                [primary]
            } else if let first = displays.first {
                [first]
            } else {
                []
            }
        }
    }
}

@MainActor
protocol BreakPresentationWindowManaging: AnyObject {
    var displayID: UInt32 { get }

    func update(frame: CGRect, isControlDisplay: Bool)
    func orderFront(makeKey: Bool)
    func relinquishControl()
    func closeAndRelease()
}

@MainActor
protocol BreakPresentationFocusManaging: AnyObject {
    func capturePriorApplication()
    func activatePresentation()
    func restorePriorApplicationIfAppropriate()
}

@MainActor
protocol BreakPresentationCoordinating: AnyObject {
    var presentedPhaseID: UUID? { get }

    func present(phaseID: UUID)
    /// A Rest the session resumed On-screen: no overlay is shown, but the
    /// presentation is owned so the menu bar can switch it.
    func presentOnScreen(phaseID: UUID)
    func reconcile()
    func dismiss(restoreFocus: Bool)
}

extension BreakPresentationCoordinating {
    /// Plain window coordinators have no On-screen state to own.
    func presentOnScreen(phaseID: UUID) {}
}

@MainActor
final class BreakPresentationWindowCoordinator:
    BreakPresentationCoordinating
{
    private let displays: () -> [BreakPresentationDisplay]
    private let selectionEvidence: () -> BreakPresentationSelectionEvidence
    private let makeWindow:
        (BreakPresentationDisplay) -> any BreakPresentationWindowManaging
    private let focusManager: any BreakPresentationFocusManaging
    private let onPresentationUnavailable: () -> Void
    private var windows: [
        UInt32: any BreakPresentationWindowManaging
    ] = [:]
    private var controlDisplayID: UInt32?

    private(set) var presentedPhaseID: UUID?

    init(
        displays: @escaping () -> [BreakPresentationDisplay],
        selectionEvidence: @escaping () -> BreakPresentationSelectionEvidence = { .unavailable },
        makeWindow: @escaping (
            BreakPresentationDisplay
        ) -> any BreakPresentationWindowManaging,
        focusManager: any BreakPresentationFocusManaging,
        onPresentationUnavailable: @escaping () -> Void = {}
    ) {
        self.displays = displays
        self.selectionEvidence = selectionEvidence
        self.makeWindow = makeWindow
        self.focusManager = focusManager
        self.onPresentationUnavailable = onPresentationUnavailable
    }

    func present(phaseID: UUID) {
        if let presentedPhaseID, presentedPhaseID != phaseID {
            dismiss(restoreFocus: false)
        }
        guard presentedPhaseID == nil else {
            reconcile()
            return
        }

        presentedPhaseID = phaseID
        focusManager.capturePriorApplication()
        reconcile()
        guard !windows.isEmpty else {
            presentedPhaseID = nil
            return
        }
        focusManager.activatePresentation()
        if let controlDisplayID {
            windows[controlDisplayID]?.orderFront(makeKey: true)
        }
    }

    func reconcile() {
        guard presentedPhaseID != nil else {
            return
        }
        let currentDisplays = uniqueDisplays(displays())
        guard !currentDisplays.isEmpty else {
            dismiss(restoreFocus: false)
            onPresentationUnavailable()
            return
        }

        let displayIDs = Set(currentDisplays.map(\.id))
        let nextControlID: UInt32
        if let controlDisplayID, displayIDs.contains(controlDisplayID) {
            nextControlID = controlDisplayID
        } else {
            // Sample before activation only at entry or loss of the owner.
            // Pointer movement and newly added screens never steal controls.
            nextControlID = BreakPresentationControlDisplaySelection.select(
                from: currentDisplays,
                evidence: selectionEvidence()
            ) ?? currentDisplays[0].id
        }

        if let controlDisplayID, controlDisplayID != nextControlID {
            // Clear the old card/keyboard owner before promoting its successor.
            // Keep the old surface until the replacement is ready to be shown.
            windows[controlDisplayID]?.relinquishControl()
        }

        for display in currentDisplays where windows[display.id] == nil {
            windows[display.id] = makeWindow(display)
        }

        for display in currentDisplays {
            windows[display.id]?.update(
                frame: display.frame,
                isControlDisplay: display.id == nextControlID
            )
        }

        for display in currentDisplays where display.id != nextControlID {
            windows[display.id]?.orderFront(makeKey: false)
        }
        windows[nextControlID]?.orderFront(makeKey: true)

        let removedIDs = windows.keys.filter {
            !displayIDs.contains($0)
        }
        for removedID in removedIDs {
            windows.removeValue(forKey: removedID)?.closeAndRelease()
        }
        controlDisplayID = nextControlID
    }

    func dismiss(restoreFocus: Bool) {
        guard presentedPhaseID != nil else {
            return
        }
        presentedPhaseID = nil
        controlDisplayID = nil
        let ownedWindows = windows.values
        windows.removeAll(keepingCapacity: false)
        for window in ownedWindows {
            window.relinquishControl()
            window.closeAndRelease()
        }
        if restoreFocus {
            focusManager.restorePriorApplicationIfAppropriate()
        }
    }

    private func uniqueDisplays(
        _ candidates: [BreakPresentationDisplay]
    ) -> [BreakPresentationDisplay] {
        var seen = Set<UInt32>()
        return candidates.filter { seen.insert($0.id).inserted }
    }
}
