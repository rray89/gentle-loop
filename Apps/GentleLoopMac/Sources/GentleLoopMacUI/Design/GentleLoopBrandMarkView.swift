import SwiftUI

import GentleLoopDesign

/// The selected approved glyph (Rhythm ring or Intervals) in its Focus and
/// Rest colors, without the Dock tile, for in-window branding. The glyph's
/// own bounds fill the frame so it stays legible at header sizes; colors
/// follow the window's light or dark scheme.
public struct GentleLoopBrandMarkView: View {
    private let explicitStyle: GentleLoopIconStyle?

    @Environment(\.gentleLoopIconStyle) private var environmentStyle
    @Environment(\.colorScheme) private var colorScheme

    /// Draws `style`, or the environment's running icon shape when nil.
    public init(style: GentleLoopIconStyle? = nil) {
        explicitStyle = style
    }

    public var body: some View {
        let elements = GentleLoopIconGeometry.dockGlyph(
            explicitStyle ?? environmentStyle
        )
        let palette = GentleLoopDesign.GentleLoopIconPalette.dock(
            colorScheme == .dark ? .dark : .light
        )
        let bounds = Self.bounds(of: elements)
        ZStack {
            ForEach(elements.indices, id: \.self) { index in
                let element = elements[index]
                GentleLoopFittedGlyphShape(
                    path: Path(element.outline),
                    bounds: bounds
                )
                .fill(
                    Color(
                        cgColor: element.ink == .rest
                            ? palette.rest.cgColor
                            : palette.focus.cgColor
                    )
                )
            }
        }
        .accessibilityHidden(true)
    }

    static func bounds(of elements: [GentleLoopIconElement]) -> CGRect {
        elements.reduce(CGRect.null) {
            $0.union($1.outline.boundingBoxOfPath)
        }
    }
}

/// Scales a glyph's design-space bounds to fit the proposed rectangle,
/// centered, preserving the approved proportions.
private struct GentleLoopFittedGlyphShape: Shape {
    let path: Path
    let bounds: CGRect

    func path(in rect: CGRect) -> Path {
        guard bounds.width > 0, bounds.height > 0 else {
            return Path()
        }
        let scale = min(rect.width / bounds.width, rect.height / bounds.height)
        let offsetX = rect.midX - bounds.midX * scale
        let offsetY = rect.midY - bounds.midY * scale
        return path.applying(
            CGAffineTransform(translationX: offsetX, y: offsetY)
                .scaledBy(x: scale, y: scale)
        )
    }
}

/// Settings > Appearance > App icon: one icon-only thumbnail button per
/// approved shape, showing the actual Dock artwork for the current scheme.
/// The current shape has a blue outline and a checkmark badge outside the
/// artwork; names are spoken and shown on hover, never drawn.
struct GentleLoopIconStylePicker: View {
    static let spacing: CGFloat = 14
    /// Room for the selected badge, which sits past the outline's corner.
    static let badgeClearance: CGFloat =
        GentleLoopIconStyleThumbnailButton.badgeSide / 2

    let preference: GentleLoopIconPreference

    var body: some View {
        HStack(spacing: Self.spacing) {
            ForEach(GentleLoopIconStyle.allCases, id: \.self) { style in
                GentleLoopIconStyleThumbnailButton(
                    style: style,
                    isSelected: preference.style == style
                ) {
                    preference.select(style)
                }
            }
        }
        .padding(.top, Self.badgeClearance)
        .padding(.trailing, Self.badgeClearance)
        .padding(.bottom, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.string("settings.icon_style"))
        .accessibilityIdentifier(AccessibilityID.settingsIconStyle)
    }
}

struct GentleLoopIconStyleThumbnailButton: View {
    static let artworkSide: CGFloat = 64
    static let inset: CGFloat = 6
    static let cornerRadius: CGFloat = 14
    static let badgeSide: CGFloat = 18
    static let selectedOutline = Color.blue

    let style: GentleLoopIconStyle
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let name = L10n.string(style.titleKey)
        Button(action: action) {
            artwork
                .frame(width: Self.artworkSide, height: Self.artworkSide)
                .padding(Self.inset)
                .background {
                    RoundedRectangle(cornerRadius: Self.cornerRadius)
                        .strokeBorder(
                            isSelected
                                ? AnyShapeStyle(Self.selectedOutline)
                                : AnyShapeStyle(.secondary.opacity(0.35)),
                            lineWidth: isSelected ? 2.5 : 1
                        )
                }
                .overlay(alignment: .topTrailing) {
                    if isSelected {
                        selectionBadge
                    }
                }
                .contentShape(
                    RoundedRectangle(cornerRadius: Self.cornerRadius)
                )
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(AccessibilityID.settingsIconStyleOption(style))
    }

    @ViewBuilder
    private var artwork: some View {
        if let image = GentleLoopAppIconImage.make(
            style: style,
            variant: colorScheme == .dark ? .dark : .light
        ) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .accessibilityHidden(true)
        } else {
            GentleLoopBrandMarkView(style: style)
                .padding(10)
        }
    }

    /// Centered on the outline's top-trailing corner, clear of the artwork.
    private var selectionBadge: some View {
        Image(systemName: "checkmark.circle.fill")
            .resizable()
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, Self.selectedOutline)
            .frame(width: Self.badgeSide, height: Self.badgeSide)
            .background(Circle().fill(.white).padding(1))
            .offset(x: Self.badgeSide / 3, y: -Self.badgeSide / 3)
            .accessibilityHidden(true)
    }
}
