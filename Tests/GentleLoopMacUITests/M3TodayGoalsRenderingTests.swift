#if DEBUG
import AppKit
import SwiftUI
import Vision
import XCTest

@testable import GentleLoopMacUI

/// Mounts the production view without ordering a window. These captures and
/// local accessibility objects do not establish real VoiceOver/GUI acceptance.
@MainActor
final class M3TodayGoalsRenderingTests: XCTestCase {
    func testApprovedFourMeasuresRenderLightDarkAndNarrowWithUncappedFocus() async throws {
        let session = try M3TodayGoalsLabSession.openIsolated(example: .overGoals)
        let projection = try XCTUnwrap(session.projection, session.errorMessage ?? "Missing projection")
        for (dark, width) in [(false, 960.0), (true, 960.0), (false, 440.0), (true, 320.0)] {
            let result = try await render(projection, dark: dark, width: width,
                name: "overflow-\(dark ? "dark" : "light")-\(Int(width))")
            let text = try recognizedText(result.bitmap).filter { !$0.isWhitespace }
            for expected in ["Focusgoal", "Restgoal", "RestTime", "AwayTime", "125%", "100%", "DailySummary"] {
                XCTAssertTrue(text.contains(expected), "Visible \(expected) at width \(width); OCR: \(text)")
            }
            XCTAssertTrue(text.contains("1h15m"), "Full actual Focus remains visible")
            XCTAssertTrue(text.contains("35m"), "Raw Rest credit is not capped to the 20m plan")
            XCTAssertTrue(text.contains("10m"))
            XCTAssertTrue(text.contains("25m"))
            XCTAssertTrue(text.contains("Restcredit:35mof20mplanned"), "Complete summary comparison at width \(width): \(text)")
            XCTAssertTrue(text.contains("RestTime10m+AwayTime25m"), "Complete summary raw split at width \(width): \(text)")
        }
        XCTAssertEqual(session.snapshot.actualIntervals.count, 3)
    }

    func testZeroPlanAndSubsecondAwayRemainVisibleWithoutInventedPercentages() async throws {
        let zero = try M3TodayGoalsLabSession.openIsolated(example: .zeroBoth)
        let zeroResult = try await render(try XCTUnwrap(zero.projection), dark: false, width: 960, name: "zero-plan")
        let zeroText = try recognizedText(zeroResult.bitmap)
        XCTAssertTrue(zeroText.contains("No planned Focus"))
        XCTAssertTrue(zeroText.contains("No planned Rest"))
        XCTAssertFalse(zeroText.contains("%"), "A zero plan must not expose a percentage")
        let away = try M3TodayGoalsLabSession.openIsolated(example: .shortAway)
        let awayResult = try await render(try XCTUnwrap(away.projection), dark: true, width: 440, name: "short-away")
        let awayText = try recognizedText(awayResult.bitmap).filter { !$0.isWhitespace }
        XCTAssertTrue(awayText.contains("4.999s"), "Positive subsecond precision survives visible rendering: \(awayText)")
        XCTAssertTrue(awayText.contains("Restcredit:4.999sof20mplanned"), "Narrow capture includes the summary comparison: \(awayText)")
        // Vision may read the zero in this small 0m label as capital O.
        // Keep the rest of the full split, especially positive Away, exact.
        XCTAssertNotNil(awayText.range(of: #"RestTime[0O]m\+AwayTime4\.999s"#, options: .regularExpression),
                        "Narrow capture includes the complete raw split: \(awayText)")
    }

    func testMountedAccessibilityLabelsRetainUncappedValueAndExplanationControls() async throws {
        let session = try M3TodayGoalsLabSession.openIsolated(example: .overGoals)
        let result = try await render(try XCTUnwrap(session.projection), dark: false, width: 960, name: "accessibility")
        guard !result.accessibility.isEmpty else {
            throw XCTSkip("The offscreen host exposes no local accessibility objects; live VoiceOver remains deferred.")
        }
        let text = result.accessibility.joined(separator: "\n")
        XCTAssertTrue(text.contains("Focus goal, 1h 15m, of 1h 00m, 125%"), text)
        XCTAssertTrue(text.contains("Rest goal, 35m, of 20m, 100%"), text)
        XCTAssertTrue(text.contains("Rest Time, 10m"), text)
        XCTAssertTrue(text.contains("Away Time, 25m"), text)
        for title in ["Focus goal", "Rest goal", "Rest Time", "Away Time"] {
            XCTAssertTrue(text.contains("About \(title)"), text)
        }
    }

    func testDurationFormattingNeverRoundsPositiveAwayToZero() {
        XCTAssertEqual(M3TodayGoalsText.duration(0), "0m")
        XCTAssertEqual(M3TodayGoalsText.duration(0.000_01), "<0.001s")
        XCTAssertEqual(M3TodayGoalsText.duration(0.25), "0.25s")
        XCTAssertEqual(M3TodayGoalsText.duration(4.999), "4.999s")
        XCTAssertEqual(M3TodayGoalsText.percentage(125), "125%")
        XCTAssertEqual(M3TodayGoalsText.percentage(100.001), ">100%")
    }

    private struct Rendered {
        let bitmap: NSBitmapImageRep
        let accessibility: [String]
    }

    private func render(_ projection: M3TodayGoalsProjection, dark: Bool, width: CGFloat, name: String) async throws -> Rendered {
        _ = NSApplication.shared
        // A 440pt surface has 400pt after production padding, so the adaptive
        // 190pt columns plus 24pt spacing still require four rows. Reserve the
        // full row stack and wrapping summary, not just the visible measures.
        let height: CGFloat = width < 500 ? 1400 : (width < 700 ? 850 : 620)
        let host = NSHostingView(rootView:
            M3TodayGoalsView(projection: projection)
                .frame(width: width)
                .padding(16)
                .frame(width: width + 32, height: height, alignment: .topLeading)
                .environment(\.colorScheme, dark ? .dark : .light)
                .background(dark ? Color.black : Color.white)
        )
        host.frame = CGRect(x: 0, y: 0, width: width + 32, height: height)
        let window = OffscreenWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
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
        let output = URL(fileURLWithPath: "/private/tmp/gentle-loop-a22-\(name)-\(UUID()).png")
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output)
        print("A22 offscreen capture: \(output.path)")
        XCTAssertFalse(window.isVisible, "An offscreen render must not order a window onto the desktop")
        return .init(bitmap: bitmap, accessibility: accessibilityText(host))
    }

    private func recognizedText(_ bitmap: NSBitmapImageRep) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage), options: [:]).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    private func accessibilityText(_ object: Any, depth: Int = 0) -> [String] {
        guard depth < 30, let element = object as? NSAccessibilityProtocol else { return [] }
        let own = [element.accessibilityLabel(), element.accessibilityValue() as? String].compactMap { $0 }
        return own + (element.accessibilityChildren() ?? []).flatMap { accessibilityText($0, depth: depth + 1) }
    }
}
#endif
