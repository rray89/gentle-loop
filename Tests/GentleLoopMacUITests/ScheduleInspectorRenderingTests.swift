#if DEBUG
import AppKit
import SwiftUI
import XCTest
import GentleLoopCore
@testable import GentleLoopMacUI

/// Offscreen, isolated visual evidence. Root serializes this suite with other
/// GUI work; no production bundle, live store or system preference is touched.
@MainActor
final class ScheduleInspectorRenderingTests: XCTestCase {
    func testReopenedLabShowsSavedScheduleAndSameClockRestoreReplacesThePage() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a06-panel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try TemporalLabStorage(root: root)
        let fixedClock = ClockReading(wallTime: TemporalLabScheduleInspectorSample.now,
                                     continuousTime: .init(scopeID: UUID(), seconds: 0))
        func openSession() throws -> TemporalLabSession {
            try TemporalLabSession(storage: storage,
                repository: CoreDataM3DataRepository.open(storeURL: storage.repositoryURL),
                clock: TemporalLabClock(source: { fixedClock }))
        }
        let initial = try openSession()
        try initial.loadScheduleInspectorSample()
        try initial.saveScenario(named: "Saved Schedule")
        let scenario = try XCTUnwrap(initial.scenarios.first)
        let reopened = try openSession()
        try reopened.loadScenario(id: scenario.id)
        let host = NSHostingView(rootView: TemporalLabScheduleInspectorPanel(session: reopened))
        host.frame = CGRect(x: 0, y: 0, width: 1_000, height: 900)
        let window = OffscreenWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        let first = try XCTUnwrap(descendants(host).compactMap { $0 as? CurrentWeekScheduleScrollView }.first,
                                 "A restored scenario must show the production Schedule without loading and overwriting with Sample")
        let pausedTime = reopened.scheduleInspectorNow()
        try reopened.loadScenario(id: scenario.id)
        XCTAssertEqual(reopened.scheduleInspectorNow(), pausedTime)
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        let replacement = try XCTUnwrap(descendants(host).compactMap { $0 as? CurrentWeekScheduleScrollView }.first)
        XCTAssertFalse(first === replacement, "Restoring at the same clock must discard stale page/editor state")
        try reopened.clearLabData()
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(descendants(host).compactMap { $0 as? CurrentWeekScheduleScrollView }.isEmpty)
    }

    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }

    func testProductionInspectorStatesRenderOffscreenWithStickyActions() async throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a06-render-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "store.sqlite"))
        try repository.install(TemporalLabScheduleInspectorSample.make(identity: UUID(), persistedCalendar: true))
        let service = PlanCommandService(store: M3SelectedDayPlanStore(repository: repository, timeZone: TemporalLabScheduleInspectorSample.zone),
                                         workdayProvider: TemporalLabScheduleInspectorSample.Workdays())
        let state = try CurrentWeekScheduleState.load(service: service, now: TemporalLabScheduleInspectorSample.now, timeZone: TemporalLabScheduleInspectorSample.zone)
        for (name, height) in [("untyped", CGFloat(540)), ("untyped-dark", CGFloat(540)), ("invalid", CGFloat(740)), ("midnight", CGFloat(740))] {
            let isDark = name.hasSuffix("dark")
            let editor = try XCTUnwrap(ScheduleBlockInspector.create(service: service,
                day: state.days[name == "midnight" ? 4 : 2], at: name == "midnight" ? 1_410 : 720,
                timeZone: state.timeZone, now: state.now))
            if name == "invalid" { editor.draft.kind = .focus; editor.draft.end = .init(minute: 721) }
            if name == "midnight" {
                editor.draft.kind = .rest
                XCTAssertTrue(editor.draft.endsAtDayBoundary)
                XCTAssertTrue(editor.canSave)
                XCTAssertNil(editor.validationMessage)
                XCTAssertEqual(editor.plan.date.storageKey, "2026-09-18")
            }
            let host = NSHostingView(rootView: ScheduleBlockInspectorView(editor: editor, close: {}, saved: {})
                .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, isDark ? .dark : .light))
            host.frame = CGRect(x: 0, y: 0, width: 320, height: height)
            let window = OffscreenWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            host.layoutSubtreeIfNeeded()
            // SwiftUI schedules display-list work on the main run loop. Yield
            // before capturing a hidden host; immediate caching only drew the
            // native text fields and was not coherent visual evidence.
            try await Task.sleep(for: .milliseconds(200))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.offscreenBitmap(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertGreaterThan(foregroundPixels(in: bitmap, rows: 0..<Int(90 * CGFloat(bitmap.pixelsHigh) / height), isDark: isDark), 80,
                                 "SwiftUI header text must render, not just embedded native fields")
            XCTAssertGreaterThan(foregroundPixels(in: bitmap, rows: Int(CGFloat(bitmap.pixelsHigh) * (height - 60) / height)..<bitmap.pixelsHigh, isDark: isDark), 40,
                                 "Footer actions must remain visibly rendered at each height")
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/private/tmp/gentle-loop-a06-inspector-\(name).png"))
        }
    }

    private func foregroundPixels(in bitmap: NSBitmapImageRep, rows: Range<Int>, isDark: Bool) -> Int {
        var count = 0
        for y in rows {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let contrasted = isDark
                    ? min(color.redComponent, color.greenComponent, color.blueComponent) > 0.65
                    : max(color.redComponent, color.greenComponent, color.blueComponent) < 0.6
                if color.alphaComponent > 0.95 && contrasted { count += 1 }
            }
        }
        return count
    }

    func testSelectionRefreshAndDeleteKeepNativeScrollPosition() throws {
        let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a06-scroll-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try CurrentWeekScheduleFixture.makeService(rootURL: root, scenario: .todayWithBlocks)
        func read() throws -> CurrentWeekScheduleState {
            try CurrentWeekScheduleState.load(service: service, now: CurrentWeekScheduleFixture.now, timeZone: CurrentWeekScheduleFixture.timeZone)
        }
        let state = try read()
        let day = state.days[2]
        let block = day.plan.blocks[2]
        let editor = try XCTUnwrap(ScheduleBlockInspector.edit(service: service, day: day, block: block, timeZone: state.timeZone, now: state.now))
        let view = CurrentWeekScheduleScrollView(frame: CGRect(x: 0, y: 0, width: 650, height: 680))
        view.update(state: state, todayRequest: 0, colorScheme: .light, editor: editor)
        view.layoutSubtreeIfNeeded()
        view.scrollView.contentView.scroll(to: CGPoint(x: 240, y: 980))
        let origin = view.scrollView.contentView.bounds.origin
        editor.confirmation = .delete
        XCTAssertTrue(editor.delete())
        view.update(state: try read(), todayRequest: 0, colorScheme: .light)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.scrollView.contentView.bounds.origin, origin)
        XCTAssertFalse(try read().days[2].plan.blocks.contains { $0.id == block.id })
    }

}
#endif
