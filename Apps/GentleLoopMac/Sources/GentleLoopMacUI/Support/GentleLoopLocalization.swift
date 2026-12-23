import Foundation

/// Bundle-backed localization shared by the macOS views and executable target.
///
/// The public surface lets the executable localize scene and menu-bar text
/// while keeping the SwiftPM-generated `Bundle.module` accessor in its owning
/// target.
public enum GentleLoopLocalization {
    public static var bundle: Bundle {
        // SwiftPM executables look beside the binary, while a conventional
        // macOS app keeps nested resource bundles in Contents/Resources.
        // Prefer the staged app location and retain Bundle.module for package
        // builds and tests.
        if let stagedURL = Bundle.main.url(
            forResource: "GentleLoop_GentleLoopMacUI",
            withExtension: "bundle"
        ), let stagedBundle = Bundle(url: stagedURL) {
            return stagedBundle
        }
        return .module
    }

    public static func string(
        _ key: String,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        localizedBundle(for: locale).localizedString(
            forKey: key,
            value: nil,
            table: nil
        )
    }

    /// The app's name as this bundle's edition shows it: the Founder edition
    /// says so wherever the name appears, so it is never mistaken for a
    /// standard test bundle.
    public static func appName(
        for edition: GentleLoopDataEdition = .current,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        string(edition == .founder ? "app.name.founder" : "app.name", locale: locale)
    }

    public static func format(
        _ key: String,
        locale: Locale = .autoupdatingCurrent,
        arguments: [CVarArg]
    ) -> String {
        String(
            format: string(key, locale: locale),
            locale: locale,
            arguments: arguments
        )
    }

    public static func compactDuration(
        seconds: TimeInterval,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        let totalMinutes = max(0, Int(seconds.rounded()) / 60)
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60

        if hours > 0, minutes > 0 {
            return format(
                "duration.compact.hours_minutes",
                locale: locale,
                arguments: [hours, minutes]
            )
        }
        if hours > 0 {
            return format(
                "duration.compact.hours",
                locale: locale,
                arguments: [hours]
            )
        }
        return format(
            "duration.compact.minutes",
            locale: locale,
            arguments: [minutes]
        )
    }

    public static func abbreviatedMinutes(
        _ minutes: Int,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        format(
            "duration.minutes.abbreviated",
            locale: locale,
            arguments: [minutes]
        )
    }

    public static func remainingMinutes(
        _ minutes: Int,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        format(
            "duration.minutes.remaining",
            locale: locale,
            arguments: [minutes]
        )
    }

    public static func focusIntervals(
        _ count: Int,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        format(
            "settings.focus_intervals.count",
            locale: locale,
            arguments: [count]
        )
    }

    public static func seconds(
        _ count: Int,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        format(
            "settings.seconds.count",
            locale: locale,
            arguments: [count]
        )
    }

    public static func accessibilityRemainingMinutes(
        phaseKey: String,
        minutes: Int,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        format(
            "accessibility.phase.minutes_remaining",
            locale: locale,
            arguments: [
                string(phaseKey, locale: locale),
                minutes,
            ]
        )
    }

    public static func compactRemainingMinutes(
        phaseKey: String,
        minutes: Int,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        format(
            "status.menu.compact_remaining",
            locale: locale,
            arguments: [
                string(phaseKey, locale: locale),
                minutes,
            ]
        )
    }

    private static func localizedBundle(for locale: Locale) -> Bundle {
        var candidates = [
            locale.identifier,
            locale.identifier.replacingOccurrences(of: "_", with: "-"),
        ]
        if let languageCode = locale.language.languageCode?.identifier {
            candidates.append(languageCode)
        }

        for candidate in candidates {
            if let path = bundle.path(
                forResource: candidate,
                ofType: "lproj"
            ), let localizedBundle = Bundle(path: path) {
                return localizedBundle
            }
        }
        return bundle
    }
}

typealias L10n = GentleLoopLocalization
