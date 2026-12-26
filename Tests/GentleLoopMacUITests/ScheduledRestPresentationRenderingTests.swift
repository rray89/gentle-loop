#if DEBUG
import AppKit
import SwiftUI
import Vision
import XCTest

import GentleLoopCore
import GentleLoopDesign
@testable import GentleLoopMacUI

/// Mounted production-view raster evidence for the secondary-display cover
/// and the menu bar Rest switch. Windows are never ordered onto the desktop;
/// injected state only; no app launch.
@MainActor
final class ScheduledRestPresentationRenderingTests: XCTestCase {
    private final class Target: ScheduledRestPresentationTarget {
        var requests: [ScheduledRestPresentationMode] = []
        func setRestPresentation(_ mode: ScheduledRestPresentationMode) { requests.append(mode) }
    }

    func testCoverWindowIsPlainDimAndCannotTakeKeyboard() async throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 640, height: 400)
        let window = SystemBreakPresentationWindow(
            displayID: 2, frame: frame,
            makeContent: { _ in AnyView(BreakPresentationCoverView()) },
            onEmergencyEscape: { XCTFail("A cover never handles Escape") })
        defer { window.closeAndRelease() }
        XCTAssertFalse(window.isVisible, "No render window may be ordered onto the user's desktop")
        XCTAssertFalse(window.canBecomeKey)
        window.cancelOperation(nil)

        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.offscreenBitmap(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try save(bitmap, name: "cover-window")
        XCTAssertEqual(try recognizedText(bitmap), "", "A cover shows no text or controls")
        for point in [CGPoint(x: 10, y: 10), CGPoint(x: 320, y: 200), CGPoint(x: 630, y: 390)] {
            let color = try XCTUnwrap(bitmap.colorAt(x: Int(point.x), y: Int(point.y))?.usingColorSpace(.sRGB))
            XCTAssertLessThan(color.brightnessComponent, 0.15, "The cover is dim at \(point)")
        }
    }

    func testBreakControlsStayClearOfTheDock() async throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 1_200, height: 800)
        let dock: CGFloat = 160
        let state = BreakPresentationViewState(
            phaseID: UUID(), remainingSeconds: 300, guidance: .lookFartherAway,
            extensionOptionsMinutes: [1, 5], isExtended: false,
            ambientSnapshot: AmbientSnapshotResolver.resolve(at: now, timeZone: TimeZone(secondsFromGMT: 0)!),
            isBreakPreview: false)
        let window = SystemBreakPresentationWindow(
            displayID: 1, frame: frame,
            makeContent: { isControl in
                AnyView(BreakPresentationView(state: state, showsPrimaryControls: isControl, send: { _ in })
                    .environment(\.colorScheme, .light)
                    .environment(\.locale, Locale(identifier: "en_US")))
            },
            onEmergencyEscape: {},
            systemUIInsets: { EdgeInsets(top: 30, leading: 0, bottom: dock, trailing: 0) })
        defer { window.closeAndRelease() }
        window.update(frame: frame, isControlDisplay: true)
        XCTAssertFalse(window.isVisible, "No render window may be ordered onto the user's desktop")

        let view = try XCTUnwrap(window.contentView)
        XCTAssertEqual(view.bounds.size, frame.size, "The break screen still covers the whole display")
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.offscreenBitmap(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try save(bitmap, name: "break-controls-above-dock")
        let lines = try recognizedLines(bitmap)
        for label in ["Focus Now", "+1 minute", "+5 minutes", "Switch to On-screen"] {
            let line = try XCTUnwrap(lines.first { $0.text.contains(label) }, "\(label) is not in \(lines)")
            XCTAssertGreaterThan(line.bottom * frame.height, dock, "\(label) is under the Dock")
        }
    }

    func testPopoverShowsTheRestSwitchForEachMode() async throws {
        let store = try makeStore()
        let controller = ScheduledRestPresentationController()
        let target = Target()

        let none = try await renderText(popover(store, controller), name: "popover-no-rest")
        XCTAssertFalse(none.contains("Switch to"))

        controller.publish(.onScreen, from: target)
        let onScreen = try await renderText(popover(store, controller), name: "popover-on-screen-rest")
        XCTAssertTrue(onScreen.contains("On-screen Rest"))
        XCTAssertTrue(onScreen.contains("Switch to Off-screen"))

        controller.publish(.offScreen, from: target)
        let offScreen = try await renderText(popover(store, controller), name: "popover-off-screen-rest")
        XCTAssertTrue(offScreen.contains("Off-screen Rest"))
        XCTAssertTrue(offScreen.contains("Switch to On-screen"))
        XCTAssertTrue(target.requests.isEmpty, "Rendering must not switch the Rest")
    }

    private func popover(_ store: GentleLoopAppStore, _ controller: ScheduledRestPresentationController) -> some View {
        StatusPopoverView(state: store.status(), ambientSnapshot: store.ambient(at: now), send: { _ in },
                          restPresentation: controller)
    }

    private let now = ISO8601DateFormatter().date(from: "2026-12-06T18:00:00Z")!

    private func makeStore() throws -> GentleLoopAppStore {
        let zone = TimeZone(secondsFromGMT: 0)!
        let reading = ClockReading(wallTime: now, continuousTime: .init(scopeID: UUID(), seconds: 100))
        return GentleLoopAppStore(
            sessionState: SessionState(activeIntent: nil, automation: .running, completedIntents: [],
                                       routineCompletedFocusCount: 0, commandResultsByID: [:]),
            timeline: try TodayTimelineSeedFactory.empty(at: now, timeZone: zone),
            timeZone: zone, clock: { reading }, configuration: .fresh(makeID: UUID.init),
            makeID: UUID.init
        )
    }

    private func renderText<Content: View>(
        _ content: Content, width: CGFloat = 420, height: CGFloat = 640, name: String
    ) async throws -> String {
        _ = NSApplication.shared
        let host = NSHostingView(rootView:
            content
                .frame(width: width - 32)
                .padding(16)
                .frame(width: width, height: height, alignment: .topLeading)
                .environment(\.colorScheme, .light)
                .environment(\.locale, Locale(identifier: "en_US"))
                .environment(\.controlActiveState, .active)
                .background(Color.white)
        )
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        let window = OffscreenWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertFalse(window.isVisible, "No render window may be ordered onto the user's desktop")

        let bitmap = try XCTUnwrap(host.offscreenBitmap(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try save(bitmap, name: name)
        let text = try recognizedText(bitmap)
        print("Scheduled Rest presentation capture \(name): \(text)")
        return text
    }

    private func save(_ bitmap: NSBitmapImageRep, name: String) throws {
        let output = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("gentle-loop-scheduled-rest-presentation-render")
            .appendingPathComponent("\(name).png")
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output)
    }

    private func recognizedText(_ bitmap: NSBitmapImageRep) throws -> String {
        try recognizedLines(bitmap).map { $0.text }
            .joined(separator: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    /// `bottom` is a share of the picture's height, counted from its lower edge.
    private func recognizedLines(_ bitmap: NSBitmapImageRep) throws -> [(text: String, bottom: CGFloat)] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        try VNImageRequestHandler(cgImage: try XCTUnwrap(bitmap.cgImage)).perform([request])
        return (request.results ?? []).compactMap { result in
            result.topCandidates(1).first.map { (text: $0.string, bottom: result.boundingBox.minY) }
        }
    }
}
#endif
