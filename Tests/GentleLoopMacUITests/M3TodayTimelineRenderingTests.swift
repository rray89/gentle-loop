#if DEBUG
import AppKit
import SwiftUI
import XCTest

@testable import GentleLoopMacUI

/// Exercises the reusable T2 view in an un-ordered window. This is offscreen
/// rendering evidence, not a GUI interaction or an accessibility acceptance test.
@MainActor
final class M3TodayTimelineRenderingTests: XCTestCase {
    func testSixStateTimelineRendersBothSchemesAndLeavesFutureActualBlank() async throws {
        let fixture = try makeProjection()
        for dark in [false, true] {
            let bitmap = try await render(
                fixture, now: fixture.observedAt, dark: dark,
                name: dark ? "six-states-dark" : "six-states-light"
            )
            let focus = dark ? RGB(0.24, 0.23, 0.46) : RGB(0.87, 0.85, 0.97)
            let rowBands = coloredRowBands(bitmap, matching: focus, minimumPixels: 80)
            XCTAssertEqual(rowBands.count, 2, "Planned and Actual should render as two aligned lanes")
            let actualBand = try XCTUnwrap(rowBands.last)
            let y = (actualBand.lowerBound + actualBand.upperBound) / 2

            // Chart x = outer padding + card padding + lane label + spacing.
            // At 15:15 the authored plan still has Focus, but Actual ends at 14:30.
            let scale = CGFloat(bitmap.pixelsWide) / 992
            let chartX: CGFloat = 16 + 20 + 72 + 12
            let chartWidth: CGFloat = 960 - 40 - 72 - 12
            let x = Int((chartX + chartWidth * (6.75 / 8)) * scale)
            let future = try XCTUnwrap(bitmap.colorAt(x: x, y: y))
            let surface = dark ? RGB(0.055, 0.073, 0.13) : RGB(0.995, 0.988, 0.974)
            XCTAssertTrue(surface.matches(future), "Future Actual must remain the empty surface")

            let palettes = dark
                ? [RGB(0.18, 0.32, 0.24), RGB(0.48, 0.37, 0.13),
                   RGB(0.27, 0.29, 0.36), RGB(0.20, 0.23, 0.29)]
                : [RGB(0.84, 0.92, 0.80), RGB(1, 0.91, 0.62),
                   RGB(0.87, 0.87, 0.88), RGB(0.70, 0.71, 0.74)]
            for palette in palettes {
                XCTAssertGreaterThan(
                    matchingPixels(bitmap, palette: palette, rows: actualBand), 100,
                    "Rest, Idle, Away and Unavailable should retain distinct fills"
                )
            }
        }
    }

    func testEarlierPresentationTimeSuppressesAllActualFacts() async throws {
        let fixture = try makeProjection()
        let bitmap = try await render(
            fixture, now: fixture.observedAt.addingTimeInterval(-1), dark: false,
            name: "clock-before-snapshot"
        )
        let bands = coloredRowBands(bitmap, matching: RGB(0.87, 0.85, 0.97), minimumPixels: 80)
        XCTAssertEqual(bands.count, 1, "Only the authored Planned lane may remain visible")
    }

    func testNarrowAdjacentExecutionsKeepIndependentRecordsInMountedView() async throws {
        let fixture = try makeProjection()
        let narrow = try XCTUnwrap(fixture.completedActual.first {
            $0.end.timeIntervalSince($0.start) == 6
        })
        let prior = try XCTUnwrap(fixture.completedActual.first { $0.end == narrow.start })
        XCTAssertEqual(prior.kind, narrow.kind)
        XCTAssertNotEqual(prior.id, narrow.id)
        XCTAssertEqual(narrow.end.timeIntervalSince(narrow.start), 6)
        _ = try await render(fixture, now: fixture.observedAt, dark: false, name: "narrow-adjacent")
    }

    private func render(
        _ projection: M3TodayTimelineProjection, now: Date, dark: Bool, name: String
    ) async throws -> NSBitmapImageRep {
        _ = NSApplication.shared
        let host = NSHostingView(rootView:
            M3TodayTimelineView(projection: projection, now: now)
                .frame(width: 960)
                .padding(16)
                .frame(width: 992, height: 460, alignment: .topLeading)
                .environment(\.colorScheme, dark ? .dark : .light)
                .background(dark ? Color.black : Color.white)
        )
        host.frame = CGRect(x: 0, y: 0, width: 992, height: 460)
        let window = OffscreenWindow(
            contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let bitmap = try XCTUnwrap(host.offscreenBitmap(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let output = URL(fileURLWithPath: "/private/tmp/gentle-loop-a21-\(name)-\(UUID()).png")
        try png.write(to: output)
        print("A21 offscreen capture: \(output.path)")
        XCTAssertFalse(window.isVisible, "Rendering must not order a window onto the user's desktop")
        // colorAt exposes channel values as calibrated RGB even when the
        // capture carries the display's ICC profile. Normalize the bitmap
        // once, then compare its sRGB channel values without a second transform.
        return try XCTUnwrap(bitmap.converting(to: .sRGB, renderingIntent: .default))
    }

    private func coloredRowBands(
        _ bitmap: NSBitmapImageRep, matching palette: RGB, minimumPixels: Int
    ) -> [Range<Int>] {
        var bands: [Range<Int>] = []
        var start: Int?
        for y in 0..<bitmap.pixelsHigh {
            let matches = matchingPixels(bitmap, palette: palette, rows: y..<(y + 1))
            if matches >= minimumPixels {
                if start == nil { start = y }
            } else if let first = start {
                bands.append(first..<y)
                start = nil
            }
        }
        if let start { bands.append(start..<bitmap.pixelsHigh) }
        return bands
    }

    private func matchingPixels(
        _ bitmap: NSBitmapImageRep, palette: RGB, rows: Range<Int>
    ) -> Int {
        var count = 0
        for y in rows {
            for x in 0..<bitmap.pixelsWide {
                if let color = bitmap.colorAt(x: x, y: y),
                   palette.matches(color) { count += 1 }
            }
        }
        return count
    }

    private struct RGB {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat

        init(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        // Both the SwiftUI literals and the normalized bitmap use sRGB.
        func matches(_ color: NSColor) -> Bool {
            abs(color.redComponent - red) < 0.022
                && abs(color.greenComponent - green) < 0.022
                && abs(color.blueComponent - blue) < 0.022
                && color.alphaComponent > 0.95
        }
    }

    private func makeProjection() throws -> M3TodayTimelineProjection {
        let formatter = ISO8601DateFormatter()
        let dayStart = try XCTUnwrap(formatter.date(from: "2026-10-01T00:00:00Z"))
        func at(_ hour: Double) -> Date { dayStart.addingTimeInterval(hour * 3600) }
        let workday = M3WorkdaySnapshot(
            ruleID: UUID(), ruleRevision: 1, localDayKey: "2026-10-01",
            startsAt: at(9), endsAt: at(16), timeZoneIdentifier: "UTC"
        )
        let day = try M3TodayTimelineDay(
            dateKey: "2026-10-01", timeZoneIdentifier: "UTC", workday: workday
        )
        func plan(_ kind: M3PlanKind, _ start: Double, _ end: Double) -> M3TodayTimelineSegment {
            let record = M3PlannedOccurrence(
                occurrenceID: UUID(), dateKey: day.dateKey, planRevision: 1, kind: kind,
                startsAt: at(start), endsAt: at(end), anchorTimeZoneIdentifier: "UTC"
            )
            return .init(
                id: "planned-\(record.occurrenceID)", lane: .planned,
                kind: kind == .focus ? .focus : .rest, start: record.startsAt,
                end: record.endsAt, source: .planned(record),
                explanation: "The authored schedule is unchanged."
            )
        }
        func actual(_ kind: M3ActualKind, _ start: Double, _ end: Double?) -> M3ActualInterval {
            .init(
                executionID: UUID(), kind: kind, startedAt: at(start),
                endedAt: end.map(at), plannedOccurrenceID: nil,
                reasonCode: "timeline.rendering-fixture", workdaySnapshot: workday
            )
        }
        let records = [
            actual(.focus, 9, 10),
            actual(.focus, 10, 10 + 6.0 / 3600),
            actual(.rest, 10 + 6.0 / 3600, 11),
            actual(.idle, 11, 11.5),
            actual(.away, 11.5, 12.5),
            actual(.unavailable, 12.5, 13),
            actual(.unknown, 13, 14)
        ]
        let completed = records.map { record in
            M3TodayTimelineSegment(
                id: "actual-\(record.executionID)", lane: .actual, kind: record.kind,
                start: record.startedAt, end: record.endedAt!,
                source: .actual(record), explanation: "Recorded \(record.kind.rawValue) interval."
            )
        }
        let open = actual(.focus, 14, nil)
        return .init(
            day: day, observedAt: at(14.5),
            planned: [plan(.focus, 9, 10), plan(.rest, 10, 10.5), plan(.focus, 10.5, 16)],
            completedActual: completed,
            openActual: .init(
                interval: open, lowerBound: open.startedAt, upperBound: workday.endsAt,
                explanation: "Focus is open; only its visible endpoint advances."
            ),
            hiddenExecutionCount: 0
        )
    }
}
#endif
