import SwiftUI

enum DaylightColor {
    static let apricot = Color(
        red: 1.0,
        green: 0.55,
        blue: 0.31
    )
    static let apricotSoft = Color(
        red: 1.0,
        green: 0.76,
        blue: 0.62
    )
    static let lilac = Color(
        red: 0.48,
        green: 0.31,
        blue: 0.94
    )
    static let lilacSoft = Color(
        red: 0.76,
        green: 0.67,
        blue: 1.0
    )
    static let graphite = Color(
        red: 0.14,
        green: 0.14,
        blue: 0.17
    )
    static let pearl = Color(
        red: 0.99,
        green: 0.98,
        blue: 0.97
    )
    static let warmMist = Color(
        red: 0.98,
        green: 0.94,
        blue: 0.91
    )
    static let darkGraphite = Color(
        red: 0.075,
        green: 0.075,
        blue: 0.095
    )
    static let darkMist = Color(
        red: 0.13,
        green: 0.115,
        blue: 0.15
    )

    static func focus(
        colorScheme: ColorScheme,
        contrast: ColorSchemeContrast
    ) -> Color {
        if colorScheme == .dark {
            return contrast == .increased
                ? Color(red: 0.92, green: 0.88, blue: 1.0)
                : Color(red: 0.82, green: 0.76, blue: 1.0)
        }
        return contrast == .increased
            ? Color(red: 0.22, green: 0.08, blue: 0.55)
            : Color(red: 0.30, green: 0.16, blue: 0.68)
    }

    static func rest(
        colorScheme: ColorScheme,
        contrast: ColorSchemeContrast
    ) -> Color {
        if colorScheme == .dark {
            return contrast == .increased
                ? Color(red: 1.0, green: 0.79, blue: 0.67)
                : Color(red: 1.0, green: 0.68, blue: 0.50)
        }
        return contrast == .increased
            ? Color(red: 0.43, green: 0.15, blue: 0.02)
            : Color(red: 0.57, green: 0.24, blue: 0.06)
    }

    static func focusFill(
        colorScheme: ColorScheme,
        contrast: ColorSchemeContrast
    ) -> Color {
        focus(colorScheme: colorScheme, contrast: contrast)
            .opacity(contrast == .increased ? 0.34 : 0.22)
    }

    static func restFill(
        colorScheme: ColorScheme,
        contrast: ColorSchemeContrast
    ) -> Color {
        rest(colorScheme: colorScheme, contrast: contrast)
            .opacity(contrast == .increased ? 0.34 : 0.22)
    }

    static func surface(colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? darkGraphite : pearl
    }
}

struct DaylightPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var systemContrast
    @Environment(\.gentleLoopIncreaseContrastOverride)
    private var increaseContrastOverride

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(DaylightColor.graphite)
            .frame(minWidth: 92)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                contrast == .increased
                                    ? Color(
                                        red: 1.0,
                                        green: 0.84,
                                        blue: 0.75
                                    )
                                    : DaylightColor.apricotSoft,
                                contrast == .increased
                                    ? Color(
                                        red: 1.0,
                                        green: 0.67,
                                        blue: 0.44
                                    )
                                    : DaylightColor.apricot,
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            }
            .opacity(isEnabled ? (configuration.isPressed ? 0.72 : 1) : 0.45)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
    }

    private var contrast: ColorSchemeContrast {
        increaseContrastOverride.map {
            $0 ? .increased : .standard
        } ?? systemContrast
    }
}
