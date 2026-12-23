import SwiftUI

import GentleLoopDesign

public struct DaylightCurrentSceneView: View {
    private let snapshot: AmbientSnapshot
    private let compact: Bool
    private let animated: Bool

    @State private var entranceProgress = 0.0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion)
    private var systemReduceMotion
    @Environment(\.accessibilityReduceTransparency)
    private var systemReduceTransparency
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.gentleLoopReduceTransparencyOverride)
    private var reduceTransparencyOverride
    @Environment(\.gentleLoopIncreaseContrastOverride)
    private var increaseContrastOverride
    @Environment(\.gentleLoopReduceMotionOverride)
    private var reduceMotionOverride

    public init(
        snapshot: AmbientSnapshot,
        compact: Bool = false,
        animated: Bool = false
    ) {
        self.snapshot = snapshot
        self.compact = compact
        self.animated = animated
    }

    public var body: some View {
        GeometryReader { proxy in
            scene(
                in: proxy.size,
                entranceProgress: effectiveEntranceProgress
            )
        }
        .onAppear(perform:beginEntrance)
        .onChange(of: reduceMotion) { _, _ in
            beginEntrance()
        }
        .accessibilityHidden(true)
    }

    private func scene(
        in size: CGSize,
        entranceProgress: Double
    ) -> some View {
        ZStack {
                LinearGradient(
                    colors: backgroundColors,
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                CurrentLineShape(verticalOffset: compact ? -0.06 : -0.02)
                    .stroke(
                        restColor.opacity(lineOpacity),
                        style: StrokeStyle(
                            lineWidth: compact ? 1.1 : 1.4,
                            lineCap: .round
                        )
                    )

                CurrentLineShape(verticalOffset: compact ? 0.08 : 0.11)
                    .stroke(
                        focusColor.opacity(lineOpacity),
                        style: StrokeStyle(
                            lineWidth: compact ? 1.05 : 1.35,
                            lineCap: .round
                        )
                    )

                currentLight(
                    in: size,
                    progress: (compact ? 0.42 : 0.34)
                        - (0.035 * (1 - entranceProgress)),
                    color: restColor
                )
                currentLight(
                    in: size,
                    progress: (compact ? 0.69 : 0.71)
                        + (0.028 * (1 - entranceProgress)),
                    color: focusColor
                )

                orb(
                    in: size,
                    entranceProgress: entranceProgress
                )
        }
        .clipShape(Rectangle())
    }

    private var reduceMotion: Bool {
        reduceMotionOverride ?? systemReduceMotion
    }

    private var effectiveEntranceProgress: Double {
        animated && !reduceMotion ? entranceProgress : 1
    }

    private func beginEntrance() {
        guard animated && !reduceMotion else {
            entranceProgress = 1
            return
        }

        entranceProgress = 0
        withAnimation(.easeOut(duration: 1.4)) {
            entranceProgress = 1
        }
    }

    private var backgroundColors: [Color] {
        if colorScheme == .dark {
            switch snapshot.phase {
            case .night:
                return [
                    DaylightColor.darkGraphite,
                    Color(red: 0.10, green: 0.09, blue: 0.16),
                ]
            case .dawn, .dusk:
                return [
                    DaylightColor.darkGraphite,
                    Color(red: 0.19, green: 0.12, blue: 0.15),
                ]
            case .day:
                return [
                    DaylightColor.darkGraphite,
                    DaylightColor.darkMist,
                ]
            }
        }

        switch snapshot.phase {
        case .night:
            return [
                Color(red: 0.91, green: 0.91, blue: 0.97),
                Color(red: 0.96, green: 0.93, blue: 0.96),
            ]
        case .dawn:
            return [
                DaylightColor.pearl,
                Color(red: 1.0, green: 0.88, blue: 0.78),
            ]
        case .day:
            return [DaylightColor.pearl, DaylightColor.warmMist]
        case .dusk:
            return [
                DaylightColor.pearl,
                Color(red: 0.94, green: 0.85, blue: 0.96),
            ]
        }
    }

    private var lineOpacity: Double {
        contrast == .increased ? 0.98 : 0.78
    }

    private var reduceTransparency: Bool {
        reduceTransparencyOverride ?? systemReduceTransparency
    }

    private var contrast: ColorSchemeContrast {
        increaseContrastOverride.map {
            $0 ? .increased : .standard
        } ?? systemContrast
    }

    private var restColor: Color {
        DaylightColor.rest(
            colorScheme: colorScheme,
            contrast: contrast
        )
    }

    private var focusColor: Color {
        DaylightColor.focus(
            colorScheme: colorScheme,
            contrast: contrast
        )
    }

    @ViewBuilder
    private func orb(
        in size: CGSize,
        entranceProgress: Double
    ) -> some View {
        if snapshot.solarArcState == .onArc {
            let finalX = 0.08 + (0.84 * snapshot.arcProgress)
            let finalY = 0.82 - (0.64 * snapshot.arcHeight)
            let x = size.width * (
                0.08 + ((finalX - 0.08) * entranceProgress)
            )
            let y = size.height * (
                0.82 - ((0.82 - finalY) * entranceProgress)
            )
            Circle()
                .fill(Color.white.opacity(0.96))
                .frame(width: compact ? 7 : 11, height: compact ? 7 : 11)
                .shadow(
                    color: restColor.opacity(
                        reduceTransparency ? 0.2 : 0.8
                    ),
                    radius: compact ? 7 : 13
                )
                .position(x: x, y: y)
        } else if snapshot.phase == .night {
            ZStack {
                Circle().fill(Color.white.opacity(0.82))
                Circle()
                    .fill(backgroundColors.last ?? DaylightColor.darkMist)
                    .offset(x: compact ? 2.5 : 4, y: compact ? -1 : -2)
            }
            .frame(width: compact ? 11 : 17, height: compact ? 11 : 17)
            .shadow(
                color: focusColor.opacity(
                    contrast == .increased ? 0.72 : 0.52
                ),
                radius: compact ? 5 : 9
            )
            .position(
                x: size.width * 0.74,
                y: size.height * (compact ? 0.30 : 0.26)
            )
        }
    }

    private func currentLight(
        in size: CGSize,
        progress: CGFloat,
        color: Color
    ) -> some View {
        Circle()
            .fill(Color.white)
            .frame(width: compact ? 4 : 6, height: compact ? 4 : 6)
            .shadow(
                color: color.opacity(reduceTransparency ? 0.35 : 0.9),
                radius: compact ? 5 : 9
            )
            .position(
                x: size.width * progress,
                y: size.height * (
                    0.55
                        + (0.12 * sin((progress * 2.2 * .pi) - 0.4))
                )
            )
    }
}

private struct CurrentLineShape: Shape {
    let verticalOffset: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let centerY = rect.height * (0.55 + verticalOffset)
        path.move(to: CGPoint(x: -8, y: centerY + (rect.height * 0.08)))
        path.addCurve(
            to: CGPoint(x: rect.width * 0.52, y: centerY),
            control1: CGPoint(
                x: rect.width * 0.18,
                y: centerY + (rect.height * 0.20)
            ),
            control2: CGPoint(
                x: rect.width * 0.34,
                y: centerY - (rect.height * 0.15)
            )
        )
        // The first control point continues the line from the previous
        // curve's last one through the join, so the join has no corner.
        path.addCurve(
            to: CGPoint(x: rect.width + 8, y: centerY - (rect.height * 0.02)),
            control1: CGPoint(
                x: rect.width * 0.68,
                y: centerY + (rect.height * 0.15 * 0.16 / 0.18)
            ),
            control2: CGPoint(
                x: rect.width * 0.82,
                y: centerY - (rect.height * 0.10)
            )
        )
        return path
    }
}
