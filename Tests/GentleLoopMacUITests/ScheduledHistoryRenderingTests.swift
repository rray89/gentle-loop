#if DEBUG
import AppKit
import SwiftUI
import Vision
import XCTest

import GentleLoopCore
@testable import GentleLoopMacUI

/// Mounts the production Insights view with an injected scheduled-breaks day,
/// without ordering a window. This is not GUI or VoiceOver acceptance.
@MainActor
final class ScheduledHistoryRenderingTests: XCTestCase {
    func testInsightsShowsAScheduledDaysRecordedTotals() async throws {
        let record = ScheduledHistoryDayViewState(
            focusDuration: 3600, restDuration: 600, idleDuration: 1800,
            remindersPausedDuration: 2400, awayDuration: 1200,
            unavailableDuration: 420, unknownDuration: 0, isIncomplete: true)
        let day = HistoryDayViewState(localDayKey: "2026-07-29", localDate: Date(timeIntervalSince1970: 1_785_340_800),
                                      availability: .recorded, insights: [], scheduledRecord: record)
        let state = InsightsViewState(days: [day], exportedWorkdayCount: 0, suggestedFileName: "history.csv",
                                      timeZoneIdentifier: "America/Vancouver", retentionPolicy: .forever)
        let bitmap = try await render(state)
        let text = try recognizedText(bitmap).filter { !$0.isWhitespace }
        for expected in ["Scheduledbreaksrecord", "Focus1h", "Rest10m", "Idle30m", "reminderspaused40m", "Away20m", "Unavailable7m",
                         "maybeincomplete", "2h"] {
            XCTAssertTrue(text.contains(expected), "Visible \(expected); OCR: \(text)")
        }
        XCTAssertFalse(text.contains("Intentoverlays"), "A scheduled day does not show the planner's overlays")
    }

    private func render(_ state: InsightsViewState) async throws -> NSBitmapImageRep {
        _ = NSApplication.shared
        let size = CGSize(width: 900, height: 1100)
        let host = NSHostingView(rootView:
            InsightsView(state: state, makeCSV: { "" }, send: { _ in })
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, .light)
                .background(Color.white)
        )
        host.frame = CGRect(origin: .zero, size: size)
        let window = OffscreenWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(host.offscreenBitmap(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertFalse(window.isVisible, "An offscreen render must not order a window onto the desktop")
        return bitmap
    }

    private func recognizedText(_ bitmap: NSBitmapImageRep) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage), options: [:]).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
#endif
