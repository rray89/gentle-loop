import SwiftUI

import GentleLoopDesign

private struct GentleLoopIconStyleKey: EnvironmentKey {
    static let defaultValue: GentleLoopIconStyle = .brandDefault
}

public extension EnvironmentValues {
    /// The running app-icon shape for menu-bar marks.
    var gentleLoopIconStyle: GentleLoopIconStyle {
        get { self[GentleLoopIconStyleKey.self] }
        set { self[GentleLoopIconStyleKey.self] = newValue }
    }
}

/// The 18 × 18 pt monochrome menu-bar mark. It paints in the hosting
/// foreground, so it follows the system menu-bar appearance. Active phases
/// draw their actual progress on the mark's single outer circle.
public struct GentleLoopStatusMarkView: View {
    private let explicitStyle: GentleLoopIconStyle?
    private let progress: Double?

    @Environment(\.gentleLoopIconStyle) private var environmentStyle

    /// Draws `style`, or the environment's running icon shape when nil.
    public init(style: GentleLoopIconStyle? = nil, progress: Double?) {
        explicitStyle = style
        self.progress = progress
    }

    public var body: some View {
        let elements = GentleLoopIconGeometry.statusMark(
            explicitStyle ?? environmentStyle,
            progress: progress
        )
        ZStack {
            ForEach(elements.indices, id: \.self) { index in
                let element = elements[index]
                GentleLoopDesignSpaceShape(
                    path: Path(element.outline),
                    designSize: GentleLoopIconGeometry.statusMarkSize
                )
                .fill(
                    element.ink == .track
                        ? AnyShapeStyle(.primary.opacity(0.2))
                        : AnyShapeStyle(.primary)
                )
            }
        }
        .frame(
            width: GentleLoopIconGeometry.statusMarkSize,
            height: GentleLoopIconGeometry.statusMarkSize
        )
        .accessibilityHidden(true)
    }
}

public extension View {
    /// Publishes the preference's running icon shape to menu-bar marks.
    func gentleLoopIconStyle(
        from preference: GentleLoopIconPreference
    ) -> some View {
        environment(\.gentleLoopIconStyle, preference.style)
    }
}

/// Maps a square y-down design space onto the proposed rectangle.
private struct GentleLoopDesignSpaceShape: Shape {
    let path: Path
    let designSize: CGFloat

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / designSize
        return path.applying(
            CGAffineTransform(translationX: rect.minX, y: rect.minY)
                .scaledBy(x: scale, y: scale)
        )
    }
}
