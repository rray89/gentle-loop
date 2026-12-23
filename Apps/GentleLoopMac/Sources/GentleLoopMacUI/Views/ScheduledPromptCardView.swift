import SwiftUI

public enum ScheduledPromptAccessibilityID {
    public static let root = "gl.prompt.root"
    public static let title = "gl.prompt.title"
    public static let subtitle = "gl.prompt.subtitle"
    public static let start = "gl.prompt.start"
    public static let skip = "gl.prompt.skip"
    public static let startOnScreen = "gl.prompt.start-on-screen"
    public static let close = "gl.prompt.close"
}

/// Notification-style card for Ask First and heads-up prompts, built from the
/// existing Daylight design elements. A close button sits at the top-left, and
/// a click anywhere on the card outside its buttons closes it too. Start is
/// the default (Return) action and Close the cancel (Escape) action; SwiftUI
/// only routes those shortcuts while the hosting panel is key, so the card
/// never captures keys otherwise.
struct ScheduledPromptCardView: View {
    let content: ScheduledPromptContent

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.accessibilityReduceTransparency)
    private var systemReduceTransparency
    @Environment(\.gentleLoopReduceTransparencyOverride)
    private var reduceTransparencyOverride
    @Environment(\.gentleLoopIncreaseContrastOverride)
    private var increaseContrastOverride

    static let cornerRadius: CGFloat = 16

    #if DEBUG
    @Environment(\.gentleLoopFounderEditionOverride)
    private var founderEditionOverride
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                mark
                VStack(alignment: .leading, spacing: 3) {
                    Text(content.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier(
                            ScheduledPromptAccessibilityID.title
                        )
                    Text(content.subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .accessibilityIdentifier(
                            ScheduledPromptAccessibilityID.subtitle
                        )
                }
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if isFounderEdition { founderTag }
            }
            if content.hasActions {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    Button(content.skipLabel) { content.onSkip() }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .accessibilityLabel(content.skipAccessibilityLabel)
                        .accessibilityIdentifier(
                            ScheduledPromptAccessibilityID.skip
                        )
                    if content.offersOnScreenStart {
                        Button(content.startOnScreenLabel) {
                            content.onStartOnScreen()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .lineLimit(1)
                        .fixedSize()
                        .accessibilityLabel(
                            content.startOnScreenAccessibilityLabel
                        )
                        .accessibilityIdentifier(
                            ScheduledPromptAccessibilityID.startOnScreen
                        )
                    }
                    Button(content.startLabel) { content.onStart() }
                        .buttonStyle(DaylightPrimaryButtonStyle())
                        .keyboardShortcut(.defaultAction)
                        .accessibilityLabel(content.startAccessibilityLabel)
                        .accessibilityIdentifier(
                            ScheduledPromptAccessibilityID.start
                        )
                }
            }
        }
        .padding(14)
        .frame(width: ScheduledPromptLayout.cardWidth(for: content), alignment: .leading)
        .background { background }
        .overlay {
            RoundedRectangle(
                cornerRadius: Self.cornerRadius,
                style: .continuous
            )
            .strokeBorder(
                .primary.opacity(contrast == .increased ? 0.45 : 0.1),
                lineWidth: contrast == .increased ? 1.5 : 1
            )
        }
        .clipShape(
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        )
        .contentShape(
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        )
        .onTapGesture { content.onClose() }
        .overlay(alignment: .topLeading) { closeButton }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Gentle Loop. \(content.title). \(content.subtitle)")
        .accessibilityIdentifier(ScheduledPromptAccessibilityID.root)
    }

    private var closeButton: some View {
        Button { content.onClose() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .background(Circle().fill(.regularMaterial))
                .overlay(
                    Circle().strokeBorder(
                        .primary.opacity(contrast == .increased ? 0.45 : 0.15),
                        lineWidth: 1
                    )
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .padding(5)
        .accessibilityLabel(content.closeAccessibilityLabel)
        .accessibilityIdentifier(ScheduledPromptAccessibilityID.close)
    }

    private var mark: some View {
        GentleLoopBrandMarkView()
            .frame(width: 22, height: 22)
            .frame(width: 38, height: 38)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(blockFill)
            )
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var background: some View {
        let shape = RoundedRectangle(
            cornerRadius: Self.cornerRadius,
            style: .continuous
        )
        if reduceTransparency {
            shape.fill(DaylightColor.surface(colorScheme: colorScheme))
        } else {
            shape.fill(.regularMaterial)
        }
    }

    private var blockFill: Color {
        switch content.blockKind {
        case .focus:
            DaylightColor.focusFill(colorScheme: colorScheme, contrast: contrast)
        case .rest:
            DaylightColor.restFill(colorScheme: colorScheme, contrast: contrast)
        }
    }

    private var reduceTransparency: Bool {
        reduceTransparencyOverride ?? systemReduceTransparency
    }

    private var contrast: ColorSchemeContrast {
        increaseContrastOverride.map { $0 ? .increased : .standard }
            ?? systemContrast
    }
}

// Founder tag: shown when the bundle is the Founder edition
// (GentleLoopDataEdition); Debug tests can force it with
// founderEditionOverride. Kept apart from the card's body.
extension ScheduledPromptCardView {
    /// Says the prompt comes from the maintainer's Founder edition, not a test bundle.
    var founderTag: some View {
        Text(L10n.string("edition.founder.uppercase"))
            .font(.caption2.bold())
            .tracking(0.7)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(.primary.opacity(contrast == .increased ? 0.16 : 0.08)))
            .accessibilityLabel(L10n.string("edition.founder.accessibility"))
            .accessibilityIdentifier(AccessibilityID.promptFounderTag)
    }

    var isFounderEdition: Bool {
        #if DEBUG
        return GentleLoopDataEdition.showsFounder(override: founderEditionOverride)
        #else
        return GentleLoopDataEdition.showsFounder(override: nil)
        #endif
    }
}
