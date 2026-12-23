import SwiftUI

/// What one display of an Off-screen scheduled Rest shows. Only the control
/// display (the pointer's display at entry, else the main display) gets the
/// full break content; every other display gets a plain cover.
enum ScheduledRestDisplaySurface: Equatable, Sendable {
    case fullContent
    case cover

    static func surface(isControlDisplay: Bool) -> Self {
        isControlDisplay ? .fullContent : .cover
    }
}

/// The secondary-display cover: one dimmed fill with no text, controls,
/// animation or timer, so a window per extra display stays cheap to create.
struct BreakPresentationCoverView: View {
    static let accessibilityID = "gl.break.cover"
    static let fill = Color(red: 0.06, green: 0.06, blue: 0.08)

    var body: some View {
        Rectangle()
            .fill(Self.fill)
            .ignoresSafeArea()
            .accessibilityElement()
            .accessibilityLabel(L10n.string("break.accessibility"))
            .accessibilityIdentifier(Self.accessibilityID)
    }
}
