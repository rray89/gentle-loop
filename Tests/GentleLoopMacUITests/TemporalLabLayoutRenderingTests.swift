#if DEBUG
import AppKit
import SwiftUI
import XCTest

import GentleLoopCore
@testable import GentleLoopMacUI

/// Bounded offscreen coverage for the actual Debug-only shell. It does not
/// launch Gentle Loop or attach to the user's Lab store.
@MainActor
final class TemporalLabLayoutRenderingTests: XCTestCase {
    func testMountedShellKeepsWorkspaceVisibleAcrossDockSizesAtMinimumWindowSize() async throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-layout-render-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try TemporalLabStorage(root: root)
        let repository = try CoreDataM3DataRepository.open(storeURL: storage.repositoryURL)
        defer { try? repository.shutdown() }
        let scopeID = UUID()
        let reading = ClockReading(
            wallTime: TemporalLabFoundationSample.start,
            continuousTime: .init(scopeID: scopeID, seconds: 0)
        )
        let session = try TemporalLabSession(
            storage: storage,
            repository: repository,
            clock: TemporalLabClock(source: { reading })
        )
        try session.loadFoundationSample()

        try await assertMountedShell(
            session: session,
            diagnosticsExpanded: false,
            requestedDockHeight: TemporalLabDockLayout.initialHeight,
            showsInvalidNameFeedback: false,
            captureName: "collapsed"
        )
        try await assertMountedShell(
            session: session,
            diagnosticsExpanded: true,
            requestedDockHeight: TemporalLabDockLayout.expandedHeight,
            showsInvalidNameFeedback: false,
            captureName: "expanded"
        )
        try await assertMountedShell(
            session: session,
            diagnosticsExpanded: true,
            requestedDockHeight: 320,
            showsInvalidNameFeedback: true,
            captureName: "enlarged"
        )
    }

    private func assertMountedShell(
        session: TemporalLabSession,
        diagnosticsExpanded: Bool,
        requestedDockHeight: CGFloat,
        showsInvalidNameFeedback: Bool,
        captureName: String
    ) async throws {
        let size = CGSize(width: 800, height: 660)
        let host = NSHostingView(rootView: TemporalLabView(
            session: session,
            diagnosticsExpandedForTesting: diagnosticsExpanded,
            historyDockHeightForTesting: requestedDockHeight,
            invalidScenarioNameFeedbackForTesting: showsInvalidNameFeedback
        ).environment(\.colorScheme, .light)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.frame = CGRect(origin: .zero, size: size)
        let window = OffscreenWindow(
            contentRect: host.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }

        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let bitmap = try XCTUnwrap(host.offscreenBitmap(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsHigh) / host.bounds.height
        let top = 0..<Int(90 * scale)
        let workspace = Int(300 * scale)..<Int(420 * scale)
        let dock = Int(560 * scale)..<Int(650 * scale)
        XCTAssertGreaterThan(foregroundPixels(in: bitmap, rows: top), 60, "The fixed shell header should render")
        XCTAssertGreaterThan(foregroundPixels(in: bitmap, rows: workspace), 80, "The central work area should stay visible")
        XCTAssertGreaterThan(foregroundPixels(in: bitmap, rows: dock), 40, "The bottom dock should render")
        try bitmap.representation(using: .png, properties: [:])?.write(
            to: URL(fileURLWithPath: "/private/tmp/gentle-loop-dock-resize-20260928-\(captureName).png")
        )
    }

    private func foregroundPixels(in bitmap: NSBitmapImageRep, rows: Range<Int>) -> Int {
        var count = 0
        for y in rows {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if color.alphaComponent > 0.95,
                   max(color.redComponent, color.greenComponent, color.blueComponent) < 0.6 {
                    count += 1
                }
            }
        }
        return count
    }
}
#endif
