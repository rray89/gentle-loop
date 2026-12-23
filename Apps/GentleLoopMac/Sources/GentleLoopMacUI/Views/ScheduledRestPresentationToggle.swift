import SwiftUI

/// The menu bar row for the scheduled Rest in progress: how it is shown and
/// a button to switch it. Renders nothing when no scheduled Rest is presented.
struct ScheduledRestPresentationToggle: View {
    static let accessibilityID = "scheduled-rest-presentation"
    static let buttonAccessibilityID = "scheduled-rest-presentation.toggle"

    let controller: any ScheduledRestPresentationControlling

    var body: some View {
        if let mode = controller.restPresentationMode {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: mode == .offScreen ? "rectangle.inset.filled" : "menubar.rectangle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.title(mode))
                        .font(.callout.weight(.medium))
                    Text(Self.explanation(mode))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button(Self.buttonTitle(mode)) { controller.toggleRestPresentation() }
                    .controlSize(.small)
                    .accessibilityIdentifier(Self.buttonAccessibilityID)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(Self.accessibilityID)
        }
    }

    static func title(_ mode: ScheduledRestPresentationMode) -> String {
        mode == .offScreen ? "Off-screen Rest" : "On-screen Rest"
    }

    static func explanation(_ mode: ScheduledRestPresentationMode) -> String {
        mode == .offScreen ? "The break screen covers your displays." : "This Rest runs without the break screen."
    }

    static func buttonTitle(_ mode: ScheduledRestPresentationMode) -> String {
        mode == .offScreen ? "Switch to On-screen" : "Switch to Off-screen"
    }
}
