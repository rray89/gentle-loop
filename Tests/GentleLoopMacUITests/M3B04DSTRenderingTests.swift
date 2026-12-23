#if DEBUG
import AppKit
import SwiftUI
import Vision
import XCTest
@testable import GentleLoopMacUI

/// Production Inspector rendered in hidden hosts only. No bundle, activation,
/// live/shared Lab, system clock/zone change or GUI acceptance is involved.
@MainActor
final class M3B04DSTRenderingTests: XCTestCase {
    func testGapFoldAndElapsedRenderInLightAndDark() async throws {
        for scenario in [M3B04DSTLabSample.Scenario.gapStart, .gapEnd, .foldStart, .spanningGap, .spanningFold] {
            let session = try M3B04DSTLabSession(scenario: scenario)
            defer { try? session.close(); try? FileManager.default.removeItem(at: session.rootURL) }
            let editor = try XCTUnwrap(session.editor)
            for dark in [false, true] {
                let result = try await render(editor, dark: dark, name: scenario.rawValue)
                let text = result.text.lowercased().filter { !$0.isWhitespace }
                XCTAssertTrue(text.contains("america/new_york"), result.text)
                XCTAssertTrue(text.contains("elapsedduration"), result.text)
                XCTAssertTrue(text.contains("save"), "Sticky Save must remain visible")
                if scenario == .gapStart || scenario == .gapEnd {
                    XCTAssertTrue(text.contains("dstgap"), result.text)
                    XCTAssertFalse(editor.canSave)
                    XCTAssertLessThan(result.saveTextContrastPixels, 20, "Disabled Save text must render with reduced contrast")
                    if let enabled = result.saveEnabled { XCTAssertFalse(enabled) }
                } else {
                    XCTAssertTrue(editor.canSave)
                    XCTAssertGreaterThan(result.saveTextContrastPixels, 40, "Valid Save text must render with enabled contrast")
                    if let enabled = result.saveEnabled { XCTAssertTrue(enabled) }
                    if scenario == .foldStart {
                        XCTAssertTrue(text.contains("firstoccurrence"), result.text)
                        XCTAssertTrue(text.contains("utc"), result.text)
                    }
                    if scenario == .spanningGap { XCTAssertTrue(text.contains("1hr"), result.text) }
                    if scenario == .spanningFold { XCTAssertTrue(text.contains("3hr"), result.text) }
                }
            }
        }
    }

    func testShortCivilFoldElapsedSaveInLightAndDark() async throws {
        for civilMinutes in [1, 2] {
            let session = try M3B04DSTLabSession(scenario: civilMinutes == 1 ? .shortFoldOne : .shortFoldTwo)
            defer { try? session.close(); try? FileManager.default.removeItem(at: session.rootURL) }
            let editor = try XCTUnwrap(session.editor)
            for dark in [false, true] {
                let result = try await render(editor, dark: dark, name: "B04-2-fold-\(civilMinutes)")
                let text = result.text.lowercased().filter { !$0.isWhitespace }
                XCTAssertTrue(editor.canSave)
                XCTAssertTrue(text.contains("firstoccurrence"), result.text)
                XCTAssertTrue(text.contains("america/new_york"), result.text)
                XCTAssertTrue(text.contains("elapsedduration"), result.text)
                XCTAssertTrue(text.contains("1hr") && text.contains("\(civilMinutes)min"), result.text)
                XCTAssertFalse(text.contains("3clockminutesapart"), result.text)
                XCTAssertGreaterThan(result.saveTextContrastPixels, 40)
                if let enabled = result.saveEnabled { XCTAssertTrue(enabled) }
            }
        }
    }

    private func render(_ editor: ScheduleBlockInspector, dark: Bool, name: String) async throws -> (text: String, saveEnabled: Bool?, saveTextContrastPixels: Int) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: ScheduleBlockInspectorView(editor: editor, close: {}, saved: {})
            .environment(\.colorScheme, dark ? .dark : .light)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.frame = CGRect(x: 0, y: 0, width: 320, height: 820)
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
        let output = URL(fileURLWithPath: "/private/tmp/gentle-loop-b04-\(name.replacingOccurrences(of: " ", with: "-"))-\(dark ? "dark" : "light").png")
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output)
        print("B04 offscreen capture: \(output.path)")
        XCTAssertFalse(window.isVisible)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage), options: [:]).perform([request])
        let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        let enabled = saveEnabled(host)
        let contrastPixels = saveTextContrastPixels(bitmap, dark: dark)
        print("B04 Save render: dark=\(dark) model=\(editor.canSave) contrastPixels=\(contrastPixels) localAX=\(String(describing: enabled))")
        return (text, enabled, contrastPixels)
    }

    /// The production Save is the rightmost footer action. Hidden inactive
    /// windows render both button fills gray, but disabled text has reduced
    /// contrast. Local AX availability is reported separately from this image.
    private func saveTextContrastPixels(_ bitmap: NSBitmapImageRep, dark: Bool) -> Int {
        let scaleX = CGFloat(bitmap.pixelsWide) / 320
        let scaleY = CGFloat(bitmap.pixelsHigh) / 820
        var count = 0
        for y in Int(782 * scaleY)..<Int(802 * scaleY) {
            for x in Int(260 * scaleX)..<Int(294 * scaleX) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let components = [color.redComponent, color.greenComponent, color.blueComponent]
                if dark ? components.min()! > 0.65 : components.max()! < 0.6 { count += 1 }
            }
        }
        return count
    }

    private func saveEnabled(_ object: Any, depth: Int = 0) -> Bool? {
        guard depth < 30, let element = object as? NSAccessibilityProtocol else { return nil }
        if element.accessibilityIdentifier() == "schedule.inspector.save" { return element.isAccessibilityEnabled() }
        for child in element.accessibilityChildren() ?? [] {
            if let value = saveEnabled(child, depth: depth + 1) { return value }
        }
        return nil
    }
}
#endif
