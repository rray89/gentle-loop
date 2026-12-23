#if DEBUG
import AppKit
import SwiftUI
import Vision
import XCTest

@testable import GentleLoopMacUI

/// Mounted production-view raster evidence only. Un-ordered SwiftUI windows
/// do not expose their accessibility tree on this host. These tests therefore
/// make no claim about keyboard, action activation, or VoiceOver acceptance.
@MainActor
final class M3TodayCurrentStatusRenderingTests: XCTestCase {
    func testFocusRendersBothThemesWithCurrentBeforeNext() async throws {
        let fixture = try presentation()
        for dark in [false, true] {
            let capture = try await render(
                fixture, dark: dark, name: dark ? "focus-dark" : "focus-light"
            )
            XCTAssertTrue(capture.text.contains("FOCUS"))
            XCTAssertTrue(capture.text.contains("Design review"))
            XCTAssertTrue(capture.text.contains("38:24"))
            XCTAssertTrue(capture.text.contains("Rest Now"))
            XCTAssertFalse(capture.text.contains("Focus Now"))
            XCTAssertTrue(capture.text.contains("Afternoon break"))
            let actual = try capture.observation(containing: "FOCUS")
            let title = try capture.observation(containing: "Design review")
            let remaining = try capture.observation(containing: "38:24")
            let next = try capture.observation(containing: "COMING NEXT")
            XCTAssertGreaterThan(actual.bounds.midY, title.bounds.midY)
            XCTAssertGreaterThan(title.bounds.midY, remaining.bounds.midY)
            XCTAssertGreaterThan(remaining.bounds.midY, next.bounds.midY)
            assertTheme(capture.bitmap, dark: dark)
        }
    }

    func testPendingActionsStayBelowNextAndLongTitlesWrapAtNarrowWidth() async throws {
        let fixture = try presentation(pending: true, longTitles: true)
        for (dark, width, name) in [
            (false, CGFloat(840), "pending-light"),
            (true, CGFloat(840), "pending-dark"),
            (false, CGFloat(320), "pending-narrow")
        ] {
            let capture = try await render(
                fixture, dark: dark, width: width, height: width < 400 ? 760 : 450,
                name: name
            )
            XCTAssertTrue(capture.text.contains(fixture.title))
            XCTAssertTrue(capture.text.contains(try XCTUnwrap(fixture.next).title))
            XCTAssertTrue(capture.text.contains("FOCUS"))
            XCTAssertFalse(capture.text.contains("38:24"))
            XCTAssertFalse(capture.text.contains("Focus Now"))
            XCTAssertFalse(capture.text.contains("Rest Now"))
            let next = try capture.observation(containing: "COMING NEXT")
            for label in ["Start Rest", "Skip Rest", "Hide for now"] {
                let action = try capture.observation(containing: label)
                XCTAssertGreaterThan(next.bounds.midY, action.bounds.midY)
            }
            for observation in capture.observations {
                XCTAssertGreaterThan(observation.bounds.minX, 0.01)
                XCTAssertLessThan(observation.bounds.maxX, 0.99)
            }
        }
    }

    func testRestTemporaryModeLocaleAndHighContrastAppearance() async throws {
        let fixture = try presentation(kind: .rest, temporary: true)
        for (locale, dark, name) in [
            ("en_US", false, "rest-temporary-12h"),
            ("en_GB", true, "rest-temporary-24h-high-contrast")
        ] {
            let capture = try await render(
                fixture, dark: dark, width: 340, height: 800,
                locale: Locale(identifier: locale), increasedContrast: dark, name: name
            )
            XCTAssertTrue(capture.text.contains("Temporary"))
            XCTAssertTrue(capture.text.contains("Off-screen Rest"))
            XCTAssertTrue(capture.text.contains("Focus Now"))
            XCTAssertTrue(capture.text.contains("End"))
            XCTAssertTrue(capture.text.contains("Switch to On-screen"))
            XCTAssertFalse(capture.text.contains("Rest Now"))
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: locale)
            formatter.timeZone = TimeZone(identifier: fixture.timeZoneIdentifier)
            formatter.dateStyle = .none
            formatter.timeStyle = .short
            let end = try XCTUnwrap(fixture.endsAt)
            XCTAssertTrue(capture.text.contains(Self.normalized("Ends at \(formatter.string(from: end))")))
        }
    }

    func testIdleRendersBothOrdinaryActionsAndInformationalNext() async throws {
        let capture = try await render(
            presentation(kind: .idle), dark: false, width: 340, height: 500, name: "idle-narrow"
        )
        for label in ["IDLE", "Focus Now", "Rest Now", "COMING NEXT", "Afternoon break"] {
            XCTAssertTrue(capture.text.contains(label))
        }
        XCTAssertFalse(capture.text.contains("Start Rest"))
        XCTAssertFalse(capture.text.contains("38:24"))
    }

    func testHiddenPendingKeepsContextWithoutDecisionControls() async throws {
        let capture = try await render(
            presentation(pending: true, hidden: true), dark: false, name: "pending-hidden"
        )
        XCTAssertTrue(capture.text.contains("Afternoon break"))
        XCTAssertTrue(capture.text.contains("Prompt hidden for now"))
        for label in ["Start Rest", "Skip Rest", "Hide for now", "Rest Now", "Focus Now"] {
            XCTAssertFalse(capture.text.contains(label))
        }
    }

    func testNonActiveActualLabelsAndOutsideScheduleRenderWithoutControls() async throws {
        for kind: M3ActualKind? in [.away, .unavailable, .unknown, nil] {
            let capture = try await render(
                presentation(kind: kind), dark: kind == .unknown, width: 340, height: 440,
                name: kind?.rawValue ?? "outside-schedule"
            )
            XCTAssertTrue(capture.text.contains(kind?.rawValue.uppercased() ?? "OUTSIDE SCHEDULE"))
            for label in ["Rest Now", "Focus Now", "Start Rest", "38:24"] {
                XCTAssertFalse(capture.text.contains(label))
            }
        }
    }

    private struct Observation {
        let text: String
        let bounds: CGRect
    }

    private struct Capture {
        let bitmap: NSBitmapImageRep
        let observations: [Observation]
        var text: String { observations.map(\.text).joined(separator: " ") }

        func observation(containing text: String) throws -> Observation {
            try XCTUnwrap(observations.first { $0.text.contains(text) },
                          "Missing rendered text \(text); recognized: \(self.text)")
        }
    }

    private func render(
        _ presentation: M3TodayCurrentPresentation, dark: Bool,
        width: CGFloat = 840, height: CGFloat = 500,
        locale: Locale = Locale(identifier: "en_US"), increasedContrast: Bool = false,
        name: String
    ) async throws -> Capture {
        _ = NSApplication.shared
        let host = NSHostingView(rootView:
            M3TodayCurrentStatusView(presentation: presentation, onAction: { _ in
                XCTFail("Rendering must not dispatch any action")
            })
                .frame(width: width - 32)
                .padding(16)
                .frame(width: width, height: height, alignment: .topLeading)
                .environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.locale, locale)
                // The card draws its gradient only when Reduce Transparency is off. Fixed
                // here so the picture does not follow the machine's accessibility setting.
                .environment(\.gentleLoopReduceTransparencyOverride, false)
                // Style the control as active without ordering or activating a window.
                .environment(\.controlActiveState, .active)
                .background(dark ? Color.black : Color.white)
        )
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        let window = OffscreenWindow(
            contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: increasedContrast
            ? (dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua)
            : (dark ? .darkAqua : .aqua))
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let bitmap = try XCTUnwrap(host.offscreenBitmap(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let output = URL(fileURLWithPath: "/private/tmp/gentle-loop-a20-render")
            .appendingPathComponent("\(name).png")
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try png.write(to: output)
        print("A20 offscreen capture: \(output.path)")
        XCTAssertFalse(window.isVisible, "No render window may be ordered onto the user's desktop")

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        let cgImage = try XCTUnwrap(bitmap.cgImage)
        try VNImageRequestHandler(cgImage: cgImage).perform([request])
        let observations = (request.results ?? []).compactMap { result -> Observation? in
            guard let text = result.topCandidates(1).first?.string else { return nil }
            return Observation(text: Self.normalized(text), bounds: result.boundingBox)
        }
        XCTAssertFalse(observations.isEmpty, "Rendered content must contain readable text")
        let capture = Capture(
            bitmap: try XCTUnwrap(bitmap.converting(to: .sRGB, renderingIntent: .default)),
            observations: observations
        )
        try capture.text.write(to: output.deletingPathExtension().appendingPathExtension("txt"),
                               atomically: true, encoding: .utf8)
        return capture
    }

    private static func normalized(_ value: String) -> String {
        value.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    private func assertTheme(_ bitmap: NSBitmapImageRep, dark: Bool) {
        var samples = 0
        var totalBrightness: CGFloat = 0
        for y in stride(from: 20, to: min(bitmap.pixelsHigh, 400), by: 8) {
            for x in stride(from: 20, to: bitmap.pixelsWide - 20, by: 8) {
                if let color = bitmap.colorAt(x: x, y: y) {
                    samples += 1
                    totalBrightness += (color.redComponent + color.greenComponent + color.blueComponent) / 3
                }
            }
        }
        XCTAssertGreaterThan(samples, 0)
        let brightness = totalBrightness / CGFloat(max(1, samples))
        if dark { XCTAssertLessThan(brightness, 0.3) }
        else { XCTAssertGreaterThan(brightness, 0.8) }
    }

    private func presentation(
        kind: M3ActualKind? = .focus, pending: Bool = false, hidden: Bool = false,
        temporary: Bool = false, longTitles: Bool = false
    ) throws -> M3TodayCurrentPresentation {
        let end = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-02T14:30:00Z"))
        let nextID = UUID()
        let token = M3TodayCurrentToken(
            presentationID: UUID(), executionID: kind == nil ? nil : UUID(),
            pending: pending ? .init(generationID: UUID(), occurrenceID: nextID, revision: 2) : nil
        )
        var actions: [M3TodayCurrentAction] = []
        func append(_ intent: M3TodayCurrentIntent, _ label: String) {
            actions.append(.init(intent: intent, label: label, token: token))
        }
        if pending {
            if !hidden {
                append(.startPending, "Start Rest")
                append(.skipPending, "Skip Rest")
                append(.hidePending, "Hide for now")
            }
        } else {
            if kind == .focus { append(.restNow, "Rest Now") }
            if kind == .rest { append(.focusNow, "Focus Now") }
            if kind == .idle {
                append(.focusNow, "Focus Now")
                append(.restNow, "Rest Now")
            }
            if temporary { append(.endTemporary, "End") }
            if kind == .rest { append(.onScreenRest, "Switch to On-screen") }
        }
        let isTimed = (kind == .focus || kind == .rest) && !pending
        let title: String
        switch kind {
        case .focus: title = longTitles
            ? "Design review for the accessible desktop experience across all supported workday scenarios"
            : "Design review"
        case .rest: title = temporary ? "Temporary Rest" : "Afternoon break"
        case .idle: title = "Idle"
        case .away: title = "Away"
        case .unavailable: title = "Unavailable"
        case .unknown: title = "Unknown"
        case nil: title = "Today’s schedule is complete"
        }
        let active = kind.map { [.focus, .rest, .idle].contains($0) } ?? false
        return .init(
            kind: kind, title: title,
            explanation: pending ? "Focus continues while you decide."
                : kind == .unknown ? "No evidence identifies this interval."
                : kind == .unavailable ? "Recorded lifecycle evidence identifies app unavailability."
                : kind == nil ? "No current execution is tracked outside today’s schedule."
                : "The current recorded execution is shown here.",
            remainingSeconds: isTimed ? 2304 : nil, endsAt: isTimed ? end : nil,
            isTemporary: temporary, restMode: kind == .rest ? .offScreen : nil,
            next: active ? .init(
                occurrenceID: nextID, kind: .rest,
                title: longTitles
                    ? "Afternoon break with a longer authored title that should remain readable in a narrow window"
                    : "Afternoon break",
                startsAt: end, endsAt: end.addingTimeInterval(900), isPending: pending
            ) : nil,
            pendingExplanation: pending
                ? (hidden ? "Prompt hidden for now. The pending occurrence is unchanged." : "Awaiting your decision.") : nil,
            outcome: nil, actions: actions, timeZoneIdentifier: "America/Los_Angeles", awaitsRecordedTransition: false
        )
    }
}
#endif
