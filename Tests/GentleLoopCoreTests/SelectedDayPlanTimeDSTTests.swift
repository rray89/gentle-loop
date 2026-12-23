import Foundation
import Testing
import GentleLoopCore

@Suite("B04 explicit selected-day civil resolution")
struct SelectedDayPlanTimeDSTTests {
    @Test("structurally invalid input is distinct from a nonexistent wall time")
    func invalidInput() throws {
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        for day in [SelectedDayPlanDate(year: 2026, month: 2, day: 30), .init(year: 0, month: 1, day: 1)] {
            #expect(throws: SelectedDayPlanTime.ResolutionError.invalidTime) {
                try SelectedDayPlanTime.resolve(on: day, minute: 600, in: zone)
            }
        }
        for minute in [-1, 1_441, Int.max] {
            #expect(throws: SelectedDayPlanTime.ResolutionError.invalidTime) {
                try SelectedDayPlanTime.instant(on: .init(year: 2026, month: 1, day: 1), minute: minute, in: zone)
            }
        }
    }

    @Test("sample installed gap/fold rules including non-hour and Vancouver current rules",
          arguments: ["America/New_York", "Europe/Berlin", "Australia/Lord_Howe", "America/Vancouver"])
    func sampledTransitions(identifier: String) throws {
        let zone = try #require(TimeZone(identifier: identifier))
        let samples = transitions(zone)
        print("B04 tzdb=\(TimeZone.timeZoneDataVersion) zone=\(identifier) sampled2026=\(samples.count)")
        // Vancouver deliberately has no assumed November rollback/count.
        if identifier != "America/Vancouver" { #expect(samples.count >= 2) }
        for sample in samples {
            let before = zone.secondsFromGMT(for: sample.addingTimeInterval(-1))
            let after = zone.secondsFromGMT(for: sample)
            guard before != after else { continue }
            var civil = Calendar(identifier: .gregorian); civil.timeZone = TimeZone(secondsFromGMT: 0)!
            let coordinate = sample.addingTimeInterval(Double(before + after) / 2)
            let c = civil.dateComponents([.year, .month, .day, .hour, .minute], from: coordinate)
            let day = SelectedDayPlanDate(year: c.year!, month: c.month!, day: c.day!)
            let minute = c.hour! * 60 + c.minute!
            let result = try SelectedDayPlanTime.resolve(on: day, minute: minute, in: zone)
            print("B04 \(identifier) \(day.storageKey) minute=\(minute) offset=\(before)->\(after) result=\(result)")
            if after > before {
                #expect(result == .gap)
                #expect(throws: SelectedDayPlanTime.ResolutionError.nonexistentTime) {
                    try SelectedDayPlanTime.instant(on: day, minute: minute, in: zone)
                }
            } else {
                let first = coordinate.addingTimeInterval(-Double(before))
                let second = coordinate.addingTimeInterval(-Double(after))
                #expect(result == .foldFirst(first))
                #expect(first < second)
                #expect(try SelectedDayPlanTime.instant(on: day, minute: minute, in: zone) == first)
                var local = civil; local.timeZone = zone
                #expect(local.dateComponents([.year, .month, .day, .hour, .minute], from: first)
                        == local.dateComponents([.year, .month, .day, .hour, .minute], from: second))
            }
            let start = try SelectedDayPlanTime.instant(on: day, minute: 0, in: zone)
            let end = try SelectedDayPlanTime.instant(on: day, minute: 1_440, in: zone)
            #expect(end.timeIntervalSince(start) == 86_400 - Double(after - before))
            let civilStart = civil.date(from: .init(year: day.year, month: day.month, day: day.day))!
            let next = civil.dateComponents([.year, .month, .day], from: civil.date(byAdding: .day, value: 1, to: civilStart)!)
            let following = SelectedDayPlanDate(year: next.year!, month: next.month!, day: next.day!)
            #expect(end == (try SelectedDayPlanTime.instant(on: following, minute: 0, in: zone)))
            #expect(end != start)
        }
        // Fixed ordinary input also proves correct behavior if a jurisdiction
        // stops changing clocks altogether in this installed database.
        let ordinary = SelectedDayPlanDate(year: 2026, month: 11, day: 15)
        if case .unique = try SelectedDayPlanTime.resolve(on: ordinary, minute: 720, in: zone) {} else {
            Issue.record("Ordinary midday should be unique in the sampled zone")
        }
    }

    @Test("named no-DST zone has a unique instant and a civil exclusive day end")
    func noDST() throws {
        let zone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let day = SelectedDayPlanDate(year: 2026, month: 11, day: 1)
        #expect(transitions(zone).isEmpty)
        let expected = ISO8601DateFormatter().date(from: "2026-10-31T16:30:00Z")!
        #expect(try SelectedDayPlanTime.resolve(on: day, minute: 90, in: zone) == .unique(expected))
        #expect(try SelectedDayPlanTime.instant(on: day, minute: 1_440, in: zone)
                .timeIntervalSince(SelectedDayPlanTime.instant(on: day, minute: 0, in: zone)) == 86_400)
    }

    @Test("non-DST political gap/fold use system offsets too")
    func politicalTransitions() throws {
        let apia = try #require(TimeZone(identifier: "Pacific/Apia"))
        #expect(try SelectedDayPlanTime.resolve(on: .init(year: 2011, month: 12, day: 30), minute: 720, in: apia) == .gap)
        let moscow = try #require(TimeZone(identifier: "Europe/Moscow"))
        #expect(try SelectedDayPlanTime.resolve(on: .init(year: 2014, month: 10, day: 26), minute: 90, in: moscow)
                == .foldFirst(ISO8601DateFormatter().date(from: "2014-10-25T21:30:00Z")!))
    }

    private func transitions(_ zone: TimeZone) -> [Date] {
        let format = ISO8601DateFormatter()
        var cursor = format.date(from: "2026-01-01T00:00:00Z")!
        let end = format.date(from: "2027-01-01T00:00:00Z")!
        var result: [Date] = []
        while let next = zone.nextDaylightSavingTimeTransition(after: cursor), next < end, next > cursor {
            result.append(next); cursor = next
        }
        return result
    }
}
