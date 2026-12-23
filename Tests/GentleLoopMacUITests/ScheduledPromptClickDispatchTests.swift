#if DEBUG
import AppKit
import SwiftUI
import Vision
import XCTest

@testable import GentleLoopMacUI

/// Real mouse events through AppKit into the production card: the card's own
/// tap-to-close must not swallow clicks on Start, Skip or the close button.
@MainActor
final class ScheduledPromptClickDispatchTests: XCTestCase {
    private enum Action: Equatable { case start, skip, startOnScreen, close }

    func testStartAndSkipClicksReachTheirButtonsNotTheCardTap() async throws {
        let start = try await click(onText: "Start")
        XCTAssertEqual(start, [.start])
        let skip = try await click(onText: "Skip")
        XCTAssertEqual(skip, [.skip])
        let onScreen = try await click(onText: "Start On-Screen Rest")
        XCTAssertEqual(onScreen, [.startOnScreen])
    }

    func testClickOnCardBodyOrCloseButtonClosesOnly() async throws {
        // Body: the empty right side of the title row, clear of all three buttons.
        let body = try await click { card, _ in
            CGPoint(x: card.width * 0.85, y: card.height - 33)
        }
        XCTAssertEqual(body, [.close])
        // Close button: 5 pt inset, 18 pt circle, top-left.
        let close = try await click { card, _ in
            CGPoint(x: 14, y: card.height - 14)
        }
        XCTAssertEqual(close, [.close])
    }

    // MARK: - Helpers

    private func click(onText text: String) async throws -> [Action] {
        try await click { size, observations in
            let box = try XCTUnwrap(
                observations.first { $0.text == text },
                "Missing \(text); recognized: \(observations.map(\.text))"
            ).bounds
            return CGPoint(x: box.midX * size.width, y: box.midY * size.height)
        }
    }

    private struct Observation {
        let text: String
        let bounds: CGRect
    }

    /// Hosts the card in a borderless window kept far off every display,
    /// recognises its text, then sends one left click at `point` (window
    /// coordinates, origin bottom-left) and returns the callbacks fired.
    private func click(
        at point: (CGSize, [Observation]) throws -> CGPoint
    ) async throws -> [Action] {
        _ = NSApplication.shared
        var fired: [Action] = []
        let content = ScheduledPromptContent(
            id: "click",
            kind: .askToStart,
            blockKind: .rest,
            title: "Time to rest",
            subtitle: "Rest · 14:00–14:10",
            onStart: { fired.append(.start) },
            onSkip: { fired.append(.skip) },
            onStartOnScreen: { fired.append(.startOnScreen) },
            onClose: { fired.append(.close) }
        )
        let host = NSHostingView(
            rootView: ScheduledPromptCardView(content: content)
                .environment(\.colorScheme, .light)
                .environment(\.locale, Locale(identifier: "en_GB"))
        )
        let size = host.fittingSize
        host.frame = CGRect(origin: .zero, size: size)
        let window = OffscreenWindow(
            contentRect: CGRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        window.orderFrontRegardless()
        XCTAssertFalse(
            NSScreen.screens.contains { $0.frame.intersects(window.frame) },
            "The click window must stay off every display"
        )
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        window.displayIfNeeded()

        let bitmap = try XCTUnwrap(host.offscreenBitmap(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: try XCTUnwrap(bitmap.cgImage)).perform([request])
        let observations = (request.results ?? []).compactMap { result -> Observation? in
            guard let text = result.topCandidates(1).first?.string else { return nil }
            return Observation(text: text, bounds: result.boundingBox)
        }

        let location = try point(size, observations)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1
            )))
        }
        try await Task.sleep(for: .milliseconds(200))
        return fired
    }
}
#endif
