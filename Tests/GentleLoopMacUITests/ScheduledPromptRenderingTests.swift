#if DEBUG
import AppKit
import SwiftUI
import Vision
import XCTest

@testable import GentleLoopMacUI

/// Offscreen raster evidence for the production prompt card. Windows are
/// never ordered onto the desktop. Panel shadow and behind-window blur are
/// drawn by the window server and are therefore approximated here.
@MainActor
final class ScheduledPromptRenderingTests: XCTestCase {
    private static let outputDirectory = URL(
        fileURLWithPath: ProcessInfo.processInfo
            .environment["GENTLE_LOOP_PROMPT_PREVIEW_DIR"]
            ?? "/private/tmp/gentle-loop-prompt-render"
    )

    func testAskToStartRestRendersTitleRangeAndBothButtons() async throws {
        let capture = try await renderCard(
            content(.askToStart, .rest), dark: false, name: "1-ask-rest-light"
        )
        for text in ["Time to rest", "14:00", "14:10", "Skip", "Start On-Screen Rest", "Start"] {
            XCTAssertTrue(capture.text.contains(text), "Missing \(text): \(capture.text)")
        }
        let title = try capture.observation(containing: "Time to rest")
        let start = try capture.observation(exactly: "Start")
        let onScreen = try capture.observation(containing: "Start On-Screen Rest")
        let skip = try capture.observation(containing: "Skip")
        XCTAssertGreaterThan(title.bounds.midY, start.bounds.midY)
        // Skip · Start On-Screen Rest · Start, all on one row.
        XCTAssertLessThan(skip.bounds.midX, onScreen.bounds.midX)
        XCTAssertLessThan(onScreen.bounds.maxX, start.bounds.minX)
        XCTAssertEqual(onScreen.bounds.midY, start.bounds.midY, accuracy: 0.05)
    }

    func testAskToStartFocusRendersFocusCopy() async throws {
        let capture = try await renderCard(
            content(.askToStart, .focus), dark: false, name: "2-ask-focus-light"
        )
        for text in ["Time to focus", "14:10", "14:50", "Start", "Skip"] {
            XCTAssertTrue(capture.text.contains(text), "Missing \(text): \(capture.text)")
        }
        XCTAssertFalse(capture.text.contains("On-Screen"), "Focus offers no On-screen start")
    }

    func testAskToStartRestRendersInDarkMode() async throws {
        let capture = try await renderCard(
            content(.askToStart, .rest), dark: true, name: "3-ask-rest-dark"
        )
        XCTAssertTrue(capture.text.contains("Time to rest"))
        XCTAssertTrue(capture.text.contains("Start"))
    }

    func testHeadsUpRendersWithoutButtons() async throws {
        let capture = try await renderCard(
            content(.headsUp, .rest), dark: false, name: "4-headsup-rest-light"
        )
        XCTAssertTrue(capture.text.contains("Rest starts soon"))
        XCTAssertTrue(capture.text.contains("14:00"))
        XCTAssertFalse(capture.text.contains("Start"))
        XCTAssertFalse(capture.text.contains("Skip"))
    }

    func testCardSitsTopCentreOfMockDesktopBelowMenuBar() async throws {
        let desktop = CGSize(width: 1512, height: 982)
        let menuBarHeight: CGFloat = 24
        let screen = ScheduledPromptScreen(
            frame: CGRect(origin: .zero, size: desktop),
            visibleFrame: CGRect(
                x: 0, y: 0, width: desktop.width,
                height: desktop.height - menuBarHeight
            )
        )
        let card = ScheduledPromptCardView(content: content(.askToStart, .rest))
        let cardSize = fittingSize(of: card, dark: false)
        let frame = ScheduledPromptLayout.frame(size: cardSize, on: screen)
        // AppKit y grows upward; SwiftUI offsets grow downward.
        let topLeft = CGPoint(x: frame.minX, y: desktop.height - frame.maxY)
        let view = ZStack(alignment: .topLeading) {
            MockDesktopBackground(dark: false)
            Rectangle()
                .fill(.white.opacity(0.55))
                .frame(width: desktop.width, height: menuBarHeight)
                .overlay(alignment: .leading) {
                    Text("  Finder   File   Edit   View   Go   Window   Help")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.black.opacity(0.85))
                }
            card
                .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
                .offset(x: topLeft.x, y: topLeft.y)
        }
        .frame(width: desktop.width, height: desktop.height, alignment: .topLeading)
        let capture = try await render(
            view, size: desktop, dark: false, name: "5-desktop-composite"
        )
        let title = try capture.observation(containing: "Time to rest")
        XCTAssertGreaterThan(title.bounds.minX, 0.3, "Card must sit in the middle")
        XCTAssertLessThan(title.bounds.maxX, 0.7, "Card must sit in the middle")
        XCTAssertGreaterThan(title.bounds.minY, 0.85, "Card must sit at the top")
    }

    // MARK: - Helpers

    private func content(
        _ kind: ScheduledPromptKind,
        _ block: ScheduledPromptBlockKind
    ) -> ScheduledPromptContent {
        let calendar = Calendar(identifier: .gregorian)
        let timeZone = TimeZone(identifier: "Europe/London")!
        var components = DateComponents(
            calendar: calendar, timeZone: timeZone,
            year: 2026, month: 12, day: 7, hour: 14, minute: 0
        )
        if block == .focus { components.minute = 10 }
        let start = components.date!
        let end = start.addingTimeInterval(block == .focus ? 40 * 60 : 10 * 60)
        return .scheduled(
            id: "preview-\(block)",
            kind: kind,
            blockKind: block,
            start: start,
            end: end,
            timeZone: timeZone,
            locale: Locale(identifier: "en_GB"),
            onStart: { XCTFail("Rendering must not dispatch Start") },
            onSkip: { XCTFail("Rendering must not dispatch Skip") }
        )
    }

    private func fittingSize<V: View>(of view: V, dark: Bool) -> CGSize {
        let host = NSHostingView(
            rootView: view.environment(\.colorScheme, dark ? .dark : .light)
        )
        return host.fittingSize
    }

    private func renderCard(
        _ content: ScheduledPromptContent,
        dark: Bool,
        name: String
    ) async throws -> Capture {
        let card = ScheduledPromptCardView(content: content)
        let cardSize = fittingSize(of: card, dark: dark)
        let margin: CGFloat = 36
        let size = CGSize(
            width: cardSize.width + margin * 2,
            height: cardSize.height + margin * 2
        )
        let view = ZStack {
            MockDesktopBackground(dark: dark)
            card.shadow(color: .black.opacity(dark ? 0.45 : 0.18), radius: 14, y: 6)
        }
        .frame(width: size.width, height: size.height)
        return try await render(view, size: size, dark: dark, name: name)
    }

    private struct Observation {
        let text: String
        let bounds: CGRect
    }

    private struct Capture {
        let observations: [Observation]
        var text: String { observations.map(\.text).joined(separator: " ") }

        func observation(containing text: String) throws -> Observation {
            try XCTUnwrap(
                observations.first { $0.text.contains(text) },
                "Missing rendered text \(text); recognized: \(self.text)"
            )
        }

        func observation(exactly text: String) throws -> Observation {
            try XCTUnwrap(
                observations.first { $0.text == text },
                "Missing rendered text \(text); recognized: \(self.text)"
            )
        }
    }

    private func render<V: View>(
        _ view: V,
        size: CGSize,
        dark: Bool,
        name: String
    ) async throws -> Capture {
        _ = NSApplication.shared
        let host = NSHostingView(
            rootView: view
                .environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.locale, Locale(identifier: "en_GB"))
                .environment(\.controlActiveState, .active)
        )
        host.frame = CGRect(origin: .zero, size: size)
        let window = OffscreenWindow(
            contentRect: host.frame, styleMask: [.borderless],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        // Force a 2x raster regardless of the host display.
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * 2),
            pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertFalse(window.isVisible, "No render window may reach the desktop")

        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(
            at: Self.outputDirectory, withIntermediateDirectories: true
        )
        let output = Self.outputDirectory.appendingPathComponent("\(name).png")
        try png.write(to: output)
        print("Prompt offscreen capture: \(output.path)")

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-GB"]
        let cgImage = try XCTUnwrap(bitmap.cgImage)
        try VNImageRequestHandler(cgImage: cgImage).perform([request])
        let observations = (request.results ?? []).compactMap { result -> Observation? in
            guard let text = result.topCandidates(1).first?.string else { return nil }
            return Observation(
                text: text.replacingOccurrences(
                    of: "\\s+", with: " ", options: .regularExpression
                ),
                bounds: result.boundingBox
            )
        }
        XCTAssertFalse(observations.isEmpty, "Rendered content must contain text")
        return Capture(observations: observations)
    }
}

/// A plain wallpaper stand-in so the material card has something to sit on.
private struct MockDesktopBackground: View {
    let dark: Bool

    var body: some View {
        LinearGradient(
            colors: dark
                ? [Color(red: 0.10, green: 0.12, blue: 0.22),
                   Color(red: 0.24, green: 0.14, blue: 0.26)]
                : [Color(red: 0.62, green: 0.74, blue: 0.93),
                   Color(red: 0.96, green: 0.78, blue: 0.70)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}
#endif
