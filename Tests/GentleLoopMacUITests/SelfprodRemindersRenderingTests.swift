#if DEBUG
import AppKit
import SwiftUI
import Vision
import XCTest

import GentleLoopCore
@testable import GentleLoopMacUI

/// Mounted production-view raster evidence for the selfprod reminder status
/// and today's pause. Windows are never ordered onto the desktop; injected
/// state only; no app launch.
@MainActor
final class SelfprodRemindersRenderingTests: XCTestCase {
    func testStatusRowRendersTitleExplanationAndRecovery() async throws {
        let text = try await renderText(
            ScheduleExecutionStatusView(
                status: .blocked(reason: "The plan for today could not be read."),
                onAction: { _ in XCTFail("Rendering must not dispatch any action") }
            ),
            name: "status-blocked"
        )
        XCTAssertTrue(text.contains("Reminders need checking"))
        XCTAssertTrue(text.contains("could not be read"))
        XCTAssertTrue(text.contains("Try Again"))
    }

    func testNilSourceRendersNothingHarmful() async throws {
        let section = ScheduleExecutionStatusSection(source: ScheduleExecutionStatusSource(), remindersPause: nil)
        XCTAssertNil(section.displayedStatus)
    }

    func testPopoverWithoutInjectionKeepsItsExistingContent() async throws {
        let store = try makeStore()
        let text = try await renderText(
            StatusPopoverView(state: store.status(), ambientSnapshot: store.ambient(at: now), send: { _ in }),
            height: 560, name: "popover-default"
        )
        XCTAssertFalse(text.contains("Pause reminders for today"))
        XCTAssertFalse(text.contains("Reminders paused for today"))
        XCTAssertTrue(text.contains("Open Gentle Loop") || text.contains("Settings"))
    }

    func testPopoverMarksOnlyTheFounderEdition() async throws {
        let store = try makeStore()
        let standard = try await renderText(
            StatusPopoverView(state: store.status(), ambientSnapshot: store.ambient(at: now), send: { _ in }),
            height: 560, name: "popover-standard-edition"
        )
        XCTAssertEqual(GentleLoopDataEdition.current, .standard)
        // Production follows the edition: only the Founder bundle is marked.
        XCTAssertTrue(StatusPopoverView.showsFounderBadge(for: .founder))
        XCTAssertFalse(StatusPopoverView.showsFounderBadge(for: .standard))
        XCTAssertFalse(standard.contains("Founder"))
        XCTAssertFalse(standard.contains("FOUNDER"))

        let founder = try await renderText(
            StatusPopoverView(
                state: store.status(), ambientSnapshot: store.ambient(at: now), send: { _ in },
                showsFounderBadgeForTesting: true
            ),
            height: 560, name: "popover-founder-edition"
        )
        XCTAssertTrue(founder.contains("Founder edition") || founder.contains("FOUNDER"))
    }

    func testAppNameSaysFounderOnlyForTheFounderEdition() {
        XCTAssertEqual(GentleLoopLocalization.appName(for: .founder, locale: Locale(identifier: "en_US")),
                       "Gentle Loop Founder")
        XCTAssertEqual(GentleLoopLocalization.appName(for: .standard, locale: Locale(identifier: "en_US")),
                       "Gentle Loop")
        XCTAssertEqual(GentleLoopLocalization.appName(), "Gentle Loop")
    }

    func testAskFirstPromptMarksOnlyTheFounderEdition() async throws {
        func card(founder: Bool?) -> some View {
            ScheduledPromptCardView(content: .scheduled(
                id: "ask", kind: .askToStart, blockKind: .focus,
                start: now, end: now.addingTimeInterval(35 * 60),
                timeZone: TimeZone(identifier: "UTC")!, locale: Locale(identifier: "en_US"),
                onStart: { XCTFail("Rendering must not start") }, onSkip: { XCTFail("Rendering must not skip") }))
                .environment(\.gentleLoopFounderEditionOverride, founder)
        }
        let standard = try await renderText(card(founder: nil), height: 200, name: "prompt-standard-edition")
        XCTAssertTrue(standard.contains("Start"))
        XCTAssertFalse(standard.contains("FOUNDER"))
        let founder = try await renderText(card(founder: true), height: 200, name: "prompt-founder-edition")
        XCTAssertTrue(founder.contains("FOUNDER"), founder)
        // The tag never squeezes the title or the full time range out of the
        // card. OCR drops spaces, so compare without whitespace.
        let compact = String(founder.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
            .replacingOccurrences(of: "\u{2013}", with: "-")
        for text in ["Timetofocus", "6:00PM-6:35PM", "Skip", "Start"] {
            XCTAssertTrue(compact.contains(text), "Missing \(text): \(founder)")
        }
    }

    func testPopoverShowsPauseToggleAndPausedStatus() async throws {
        let store = try makeStore()
        store.remindersPause.pauseToday()
        let source = ScheduleExecutionStatusSource(status: .running)
        let text = try await renderText(
            StatusPopoverView(
                state: store.status(), ambientSnapshot: store.ambient(at: now), send: { _ in },
                remindersPause: store.remindersPause, executionStatus: source
            ),
            height: 700, name: "popover-paused"
        )
        XCTAssertTrue(text.contains("Pause reminders for today"))
        XCTAssertTrue(text.contains("Reminders paused for today"))
        XCTAssertTrue(text.contains("Resume Reminders"))

        store.remindersPause.resumeToday()
        let resumed = try await renderText(
            StatusPopoverView(
                state: store.status(), ambientSnapshot: store.ambient(at: now), send: { _ in },
                remindersPause: store.remindersPause, executionStatus: source
            ),
            height: 700, name: "popover-running"
        )
        XCTAssertTrue(resumed.contains("Reminders are on"))
        XCTAssertFalse(resumed.contains("Reminders paused for today"))
    }

    func testSettingsToggleCopyExplainsTheScope() async throws {
        let store = try makeStore()
        let text = try await renderText(
            Form { RemindersPausedTodayToggle(store: store.remindersPause) }.formStyle(.grouped),
            height: 200, name: "settings-toggle"
        )
        XCTAssertTrue(text.contains("Pause reminders for today"))
        XCTAssertTrue(text.contains("block in progress continues"))
        XCTAssertTrue(text.contains("resume automatically tomorrow"))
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
        _ content: Content, width: CGFloat = 420, height: CGFloat = 160, name: String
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
        let output = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("gentle-loop-selfprod-reminders-render")
            .appendingPathComponent("\(name).png")
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: output)

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        try VNImageRequestHandler(cgImage: try XCTUnwrap(bitmap.cgImage)).perform([request])
        let text = (request.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        print("Selfprod reminders capture \(name): \(output.path) :: \(text)")
        return text
    }
}
#endif
