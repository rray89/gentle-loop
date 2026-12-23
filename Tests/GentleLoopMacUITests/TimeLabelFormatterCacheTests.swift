#if DEBUG
import Foundation
import Testing
@testable import GentleLoopMacUI

@Suite("Time labels reuse one formatter per locale and read the same")
struct TimeLabelFormatterCacheTests {
    private func uncached(_ minute: Int, _ locale: Locale) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = calendar.date(from: DateComponents(year: 2001, month: 1, day: 15,
                                                      hour: minute / 60, minute: minute % 60))!
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = locale
        formatter.timeZone = calendar.timeZone
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    @Test func everyHalfHourMatchesAFreshFormatter() {
        for identifier in ["en_US", "en_GB", "zh_Hans_CN", "de_DE", "ja_JP"] {
            let locale = Locale(identifier: identifier)
            for minute in stride(from: 0, to: 24 * 60, by: 30) {
                #expect(GentleLoopConfigurationPresentation.timeLabel(for: minute, locale: locale)
                    == uncached(minute, locale), "\(identifier) \(minute)")
            }
        }
        #expect(GentleLoopConfigurationPresentation.timeLabel(for: 0, locale: Locale(identifier: "en_US")) == "12:00\u{202F}AM")
        #expect(GentleLoopConfigurationPresentation.timeLabel(for: 13 * 60 + 30, locale: Locale(identifier: "en_GB")) == "13:30")
    }

    // An explicit hour cycle is spelled in the identifier (en_US@hours=h23).
    // The identifier-equal case comes from the system 24-hour setting on
    // Locale.current, which a test cannot set; the cache key carries the hour
    // cycle for it. This checks both spellings format as a fresh formatter.
    @Test func anotherHourCycleGetsItsOwnFormatter() {
        let twelve = Locale(components: .init(identifier: "en_US"))
        var components = Locale.Components(identifier: "en_US")
        components.hourCycle = .zeroToTwentyThree
        let twentyFour = Locale(components: components)
        #expect(GentleLoopConfigurationPresentation.timeLabel(for: 13 * 60 + 30, locale: twelve) == uncached(13 * 60 + 30, twelve))
        #expect(GentleLoopConfigurationPresentation.timeLabel(for: 13 * 60 + 30, locale: twentyFour) == uncached(13 * 60 + 30, twentyFour))
        #expect(uncached(13 * 60 + 30, twelve) != uncached(13 * 60 + 30, twentyFour))
        #expect(twentyFour.hourCycle == .zeroToTwentyThree && twelve.hourCycle == .oneToTwelve)
    }

    @Test func aLocaleChangeClearsTheFormatters() {
        let cache = TimeLabelFormatters.shared
        let first = cache.formatter(for: Locale(identifier: "fr_FR"))
        #expect(cache.formatter(for: Locale(identifier: "fr_FR")) === first)
        NotificationCenter.default.post(name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        #expect(cache.formatter(for: Locale(identifier: "fr_FR")) !== first)
    }
}

@Suite("Workday time fields keep a minute of the day")
struct WorkdayTimeFieldTests {
    @Test func everyMinuteRoundTrips() {
        for minute in 0..<(24 * 60) {
            #expect(WorkdayTimeField.minute(of: WorkdayTimeField.date(for: minute)) == minute)
        }
        #expect(WorkdayTimeField.minute(of: WorkdayTimeField.date(for: 24 * 60)) == 0)
        #expect(WorkdayTimeField.minute(of: WorkdayTimeField.date(for: -30)) == 24 * 60 - 30)
    }
}
#endif
