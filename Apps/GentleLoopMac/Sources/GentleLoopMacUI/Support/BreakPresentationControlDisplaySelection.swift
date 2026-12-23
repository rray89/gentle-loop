import CoreGraphics

/// A bounded observation in AppKit global screen coordinates. An unavailable
/// or ineligible observation falls through; it never changes display coverage.
struct BreakPresentationSelectionEvidence: Equatable, Sendable {
    let pointerLocation: CGPoint?
    let frontmostWindowDisplayID: UInt32?

    static let unavailable = Self(pointerLocation: nil, frontmostWindowDisplayID: nil)
}

enum BreakPresentationControlDisplaySelection {
    static func select(
        from displays: [BreakPresentationDisplay],
        evidence: BreakPresentationSelectionEvidence
    ) -> UInt32? {
        if let pointer = evidence.pointerLocation,
           pointer.x.isFinite, pointer.y.isFinite,
           let display = displays.first(where: { $0.frame.contains(pointer) }) {
            return display.id
        }
        if let frontmostID = evidence.frontmostWindowDisplayID,
           displays.contains(where: { $0.id == frontmostID }) {
            return frontmostID
        }
        return displays.first(where: \.isPrimary)?.id ?? displays.first?.id
    }
}
