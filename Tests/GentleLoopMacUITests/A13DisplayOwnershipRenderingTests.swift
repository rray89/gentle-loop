#if DEBUG
import AppKit
import SwiftUI
import Vision
import XCTest
@testable import GentleLoopMacUI

/// Raster/OCR evidence from un-ordered windows only. Card captures use the
/// production Reduce Transparency fallback because offscreen material blur is
/// not composited reliably. It does not prove physical
/// overlays, keyboard dispatch, accessibility, Spaces, or native runtime launch.
@MainActor
final class A13DisplayOwnershipRenderingTests: XCTestCase {
    private let output = URL(fileURLWithPath: "/private/tmp/gentle-loop-a13-render-\(UUID())")

    func testCoordinatorSelectedProductionRolesRenderInBothThemes() async throws {
        let session = M3DisplayOwnershipLabSession()
        session.load(.pointerSecondary)
        defer { session.close() }
        let state = try XCTUnwrap(session.viewState())
        for dark in [false, true] {
            for window in session.openWindows {
                let text = try await render(state: state, window: window, dark: dark,
                                            name: "initial-display-\(window.displayID)-\(dark ? "dark" : "light")")
                XCTAssertTrue(text.contains("2:59"), text)
                if window.isControlDisplay {
                    for label in ["Focus Now", "+1 minute", "+5 minutes", "Switch to On-screen Rest"] {
                        XCTAssertTrue(text.contains(label), text)
                    }
                } else {
                    for label in ["Focus Now", "+1 minute", "+5 minutes", "Switch to On-screen Rest", "Keep Break Screen"] {
                        XCTAssertFalse(text.contains(label), text)
                    }
                    XCTAssertTrue(text.contains("Break controls are on another screen"), text)
                    XCTAssertFalse(text.contains("main display"), text)
                }
            }
        }
    }

    func testRemovedOwnerCardDoesNotLeakToSuccessorInEitherTheme() async throws {
        let session = M3DisplayOwnershipLabSession()
        session.load(.pointerSecondary)
        defer { session.close() }
        let state = try XCTUnwrap(session.viewState())
        let oldOwner = try XCTUnwrap(session.controlWindow)
        session.sendEscape(toDisplayID: oldOwner.displayID)
        for dark in [false, true] {
            let text = try await render(state: state, window: oldOwner, dark: dark,
                                        name: "old-owner-card-\(dark ? "dark" : "light")-reduced-transparency")
            XCTAssertTrue(text.contains("Keep resting on-screen?"), text)
            XCTAssertTrue(text.contains("Keep Break Screen"), text)
        }
        session.removeControlDisplay()
        let newOwner = try XCTUnwrap(session.controlWindow)
        XCTAssertFalse(oldOwner.escapeSession.showsConfirmationCard)
        XCTAssertEqual(session.phaseID, state.phaseID)
        for dark in [false, true] {
            let text = try await render(state: state, window: newOwner, dark: dark,
                                        name: "successor-clear-\(dark ? "dark" : "light")")
            XCTAssertTrue(text.contains("Focus Now"), text)
            XCTAssertFalse(text.contains("Keep resting on-screen?"), text)
            XCTAssertFalse(text.contains("Keep Break Screen"), text)
        }
    }

    private func render(state: BreakPresentationViewState, window: M3DisplayOwnershipLabWindow,
                        dark: Bool, name: String) async throws -> String {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: BreakPresentationView(
            state: state, showsPrimaryControls: window.isControlDisplay,
            send: { _ in XCTFail("Rendering cannot execute a Rest action") },
            dismissPresentation: { XCTFail("Rendering cannot dismiss a live presentation") },
            escapeSession: window.escapeSession, usesConfirmationCancelShortcut: false
        )
            .frame(width: 900, height: 440)
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.controlActiveState, .active)
            .environment(\.gentleLoopReduceTransparencyOverride,
                         window.escapeSession.showsConfirmationCard ? true : nil)
        )
        host.frame = CGRect(x: 0, y: 0, width: 900, height: 440)
        let nativeWindow = OffscreenWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        nativeWindow.isReleasedWhenClosed = false
        nativeWindow.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        nativeWindow.contentView = host
        defer { nativeWindow.contentView = nil; nativeWindow.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        nativeWindow.displayIfNeeded()
        XCTAssertFalse(nativeWindow.isVisible, "Render windows must never be ordered")
        XCTAssertEqual(host.bounds.size, CGSize(width: 900, height: 440))
        let bitmap = try XCTUnwrap(host.offscreenBitmap(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let image = output.appendingPathComponent("\(name).png")
        try png.write(to: image)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([request])
        let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ").replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        try text.write(to: image.deletingPathExtension().appendingPathExtension("txt"), atomically: true, encoding: .utf8)
        print("A13 non-displayed production render: \(image.path)")
        return text
    }
}
#endif
