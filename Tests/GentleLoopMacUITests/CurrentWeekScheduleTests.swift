import AppKit
import SwiftUI
import XCTest
import GentleLoopCore
@testable import GentleLoopMacUI

@MainActor
final class CurrentWeekScheduleTests: XCTestCase {
    #if DEBUG
    // These cases require the Debug-only persisted CurrentWeekScheduleFixture.
    func testPersistedReadKeepsPlansAndEmptyDaysHonestWithoutWriting() throws {
        let root = newRoot()
        let service = try CurrentWeekScheduleFixture.makeService(rootURL: root, scenario: .todayWithBlocks)
        let sqlite = root.appending(path: "gentle-loop-v1.sqlite")
        let before = try Data(contentsOf: sqlite)
        let state = try read(service)
        XCTAssertEqual(state.days.map(\.id.storageKey), (24...30).map { "2026-08-\($0)" })
        XCTAssertEqual(state.todayIndex, 2)
        XCTAssertEqual(state.currentMinute, 742)
        XCTAssertEqual(state.days[2].plan.blocks.map(\.note), ["Write M3 PRD", "Walk outside", "Design review"])
        XCTAssertFalse(state.days[5].workday.isEnabled)
        XCTAssertTrue(state.days[6].workday.isEnabled, "A tracked Sunday must not be classified as weekend/Not tracked")
        XCTAssertEqual(state.days[5].plan.revision, 0)
        XCTAssertEqual(state.days[5].plan.blocks, [])
        XCTAssertEqual(try Data(contentsOf: sqlite), before, "Browsing must not seed or rewrite persisted plans")

        let today = state.days[2]
        try service.save(blocks: [], for: today.id, expectedRevision: today.plan.revision, within: today.workday)
        XCTAssertEqual(try read(service).days[2].plan.blocks, [], "A refresh must read the real updated source")
    }

    func testTodayWithoutBlocksStillHasTodayAndWorkday() throws {
        let service = try CurrentWeekScheduleFixture.makeService(rootURL: newRoot(), scenario: .todayWithoutBlocks)
        let state = try read(service)
        XCTAssertEqual(state.todayIndex, 2)
        XCTAssertEqual(state.days[2].plan.blocks, [])
        XCTAssertTrue(state.days[2].workday.isEnabled)
        XCTAssertFalse(state.days[1].plan.blocks.isEmpty)
        let saturday = try CurrentWeekScheduleState.load(service: service, now: iso("2026-08-29T19:22:00Z"), timeZone: CurrentWeekScheduleFixture.timeZone)
        XCTAssertEqual(saturday.todayIndex, 5)
        XCTAssertFalse(saturday.days[5].workday.isEnabled)
        XCTAssertTrue(saturday.days[5].isToday, "An untracked day still receives the Today treatment")
    }

    func testFixtureRefusesExistingAndLivePaths() throws {
        let root = newRoot()
        _ = try CurrentWeekScheduleFixture.makeService(rootURL: root, scenario: .todayWithBlocks)
        XCTAssertThrowsError(try CurrentWeekScheduleFixture.makeService(rootURL: root, scenario: .todayWithoutBlocks))
        XCTAssertThrowsError(try CurrentWeekScheduleFixture.makeService(rootURL: URL(fileURLWithPath: "/Users/someone/Library/Application Support/Gentle Loop"), scenario: .todayWithBlocks))
    }

    #endif

    func testCurrentWeekUsesAnchorZoneAtSundayMondayBoundary() throws {
        let service = emptyService()
        let instant = iso("2026-03-09T00:30:00Z")
        let vancouver = try CurrentWeekScheduleState.load(service: service, now: instant, timeZone: TimeZone(identifier: "America/Vancouver")!)
        let tokyo = try CurrentWeekScheduleState.load(service: service, now: instant, timeZone: TimeZone(identifier: "Asia/Tokyo")!)
        XCTAssertEqual(vancouver.days.first?.id.storageKey, "2026-03-02")
        XCTAssertEqual(vancouver.days.last?.id.storageKey, "2026-03-08")
        XCTAssertEqual(vancouver.todayIndex, 6)
        XCTAssertEqual(vancouver.currentMinute, 17 * 60 + 30)
        XCTAssertEqual(tokyo.days.first?.id.storageKey, "2026-03-09")
        XCTAssertEqual(tokyo.todayIndex, 0)
        XCTAssertEqual(tokyo.currentMinute, 9 * 60 + 30)
    }

    func testDSTWallMinutesAndYearBoundaryDoNotUseElapsedDayArithmetic() throws {
        let service = emptyService()
        let zone = TimeZone(identifier: "America/Vancouver")!
        let spring = try CurrentWeekScheduleState.load(service: service, now: iso("2026-03-08T10:30:00Z"), timeZone: zone)
        XCTAssertEqual(spring.currentMinute, 210, "03:30 stays at the wall-clock position after the skipped hour")
        // Use a historical fold. Future local-time rules can change with tzdb
        // updates; Vancouver's November 2026 pair is not a fold in tzdb 2026c.
        let firstInstant = iso("2025-11-02T08:30:00Z")
        let secondInstant = iso("2025-11-02T09:30:00Z")
        let firstOffset = zone.secondsFromGMT(for: firstInstant)
        let secondOffset = zone.secondsFromGMT(for: secondInstant)
        print("Schedule timezone evidence: tzdb=\(TimeZone.timeZoneDataVersion), zone=\(zone.identifier), 2025-11-02T08:30Z offset=\(firstOffset), 2025-11-02T09:30Z offset=\(secondOffset)")
        XCTAssertEqual(firstOffset, -7 * 3_600)
        XCTAssertEqual(secondOffset, -8 * 3_600)
        let foldFirst = try CurrentWeekScheduleState.load(service: service, now: firstInstant, timeZone: zone)
        let foldSecond = try CurrentWeekScheduleState.load(service: service, now: secondInstant, timeZone: zone)
        XCTAssertEqual(foldFirst.currentMinute, 90)
        XCTAssertEqual(foldSecond.currentMinute, 90)
        XCTAssertEqual(foldFirst.days.map(\.id), foldSecond.days.map(\.id))
        for text in ["2026-11-01T08:30:00Z", "2026-11-01T09:30:00Z"] {
            let date = iso(text)
            let projection = try CurrentWeekScheduleState.load(service: service, now: date, timeZone: zone)
            print("Schedule timezone diagnostic: \(text), offset=\(zone.secondsFromGMT(for: date)), projectedMinute=\(projection.currentMinute)")
        }
        let newYear = try CurrentWeekScheduleState.load(service: service, now: iso("2027-01-01T20:00:00Z"), timeZone: zone)
        XCTAssertEqual(newYear.days.first?.id.storageKey, "2026-12-28")
        XCTAssertEqual(newYear.days.last?.id.storageKey, "2027-01-03")
        XCTAssertEqual(Set(newYear.days.map(\.id)).count, 7)
        XCTAssertEqual(CurrentWeekScheduleState.timeLabel(135, locale: Locale(identifier: "en_US")).replacingOccurrences(of: "\u{202f}", with: " "), "2:15 AM")
        XCTAssertEqual(CurrentWeekScheduleState.timeLabel(810, locale: Locale(identifier: "en_GB")), "13:30")
    }

    func testFailedReadDoesNotMasqueradeAsAnEmptyWeek() {
        let service = PlanCommandService(store: FailingStore(), workdayProvider: FullWorkday())
        XCTAssertThrowsError(try read(service))
    }

    func testViewportMatrixTodayAndClipping() {
        for width: CGFloat in [480, 664, 895, 896, 1_050, 1_400] {
            let layout = CurrentWeekScheduleLayout(viewport: CGSize(width: width, height: 480))
            XCTAssertGreaterThanOrEqual(layout.dayWidth, 128)
            XCTAssertEqual(layout.needsHorizontalScroll, width < 896)
            if width >= 896 { XCTAssertEqual(layout.gridWidth, width, accuracy: 0.001) }
            for day in 0..<7 {
                for minute: Double in [0, 742, 1_439] {
                    let origin = layout.todayOrigin(dayIndex: day, minute: minute)
                    XCTAssertGreaterThanOrEqual(origin.x, 0)
                    XCTAssertLessThanOrEqual(origin.x, max(0, layout.gridWidth - width))
                    XCTAssertGreaterThanOrEqual(origin.y, 0)
                    XCTAssertLessThanOrEqual(origin.y, CurrentWeekScheduleLayout.gridHeight - 480)
                    let todayMidpoint = (CGFloat(day) + 0.5) * layout.dayWidth
                    XCTAssertTrue((origin.x...(origin.x + width)).contains(todayMidpoint))
                    XCTAssertTrue((origin.y...(origin.y + 480)).contains(minute * CurrentWeekScheduleLayout.pointsPerMinute))
                }
            }
            let short = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 780, endMinute: 783, note: "Short Rest")
            let frame = layout.blockFrame(short)
            XCTAssertGreaterThanOrEqual(frame.minX, 0)
            XCTAssertLessThanOrEqual(frame.maxX, layout.dayWidth)
            XCTAssertEqual(frame.height, 3.6, accuracy: 0.001, "Short blocks must not inflate into neighboring time ranges")
        }
    }

    func testShortBlocksShowOnlyTheTextThatFits() {
        let layout = CurrentWeekScheduleLayout(viewport: CGSize(width: 1_050, height: 480))
        func text(_ minutes: Int) -> CurrentWeekScheduleLayout.BlockText {
            CurrentWeekScheduleLayout.blockText(height: layout.blockFrame(
                SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 780, endMinute: 780 + minutes, note: "Rest")).height)
        }
        XCTAssertEqual([3, 5, 9].map(text), [.none, .none, .none])
        XCTAssertEqual([10, 14].map(text), [.smallTitle, .smallTitle])
        XCTAssertEqual([15, 30].map(text), [.title, .title])
        XCTAssertEqual([35, 90].map(text), [.titleAndTime, .titleAndTime])
    }

    func testFocusTextIsReadableOnBothSurfaces() throws {
        func luminance(_ color: Color) throws -> CGFloat {
            let rgb = try XCTUnwrap(NSColor(color).usingColorSpace(.sRGB))
            func linear(_ value: CGFloat) -> CGFloat {
                value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        }
        for scheme in [ColorScheme.light, .dark] {
            let values = try [luminance(ScheduleCalendarColor.focusForeground(colorScheme: scheme, contrast: .standard)),
                              luminance(DaylightColor.surface(colorScheme: scheme))].sorted()
            XCTAssertGreaterThan((values[1] + 0.05) / (values[0] + 0.05), 4.5, "\(scheme)")
        }
    }

    #if DEBUG
    // Production rendering with the same Debug-only persisted fixture.
    func testAccessibleLabelsCarryTypeTimeDateAndReadOnlyMeaning() throws {
        let service = try CurrentWeekScheduleFixture.makeService(rootURL: newRoot(), scenario: .todayWithBlocks)
        // Today's fixture plan: Focus 12:15-13:00, Rest 13:00-13:15, Focus 13:15-14:30.
        // A block can be opened ("Edit block") before it starts, and a Focus
        // also while it is in progress (its end alone can change). A Rest in
        // progress and every ended block are read only.
        let cases: [(now: String, expected: [String])] = [
            ("2026-08-26T19:22:00Z", ["Edit block", "Edit block", "Edit block"]), // 12:22, first Focus in progress
            ("2026-08-26T20:05:00Z", ["read only", "read only", "Edit block"]),   // 13:05, Rest in progress
            ("2026-08-26T21:45:00Z", ["read only", "read only", "read only"]),    // 14:45, all ended
        ]
        for (now, expected) in cases {
            let state = try read(service, now: iso(now))
            let today = state.days[state.todayIndex]
            let label = state.dayAccessibilityLabel(today)
            XCTAssertTrue(label.contains("Today"))
            XCTAssertTrue(label.contains("read only"))
            XCTAssertEqual(today.plan.blocks.count, expected.count)
            for (block, meaning) in zip(today.plan.blocks, expected) {
                let blockLabel = state.blockAccessibilityLabel(block, on: today)
                XCTAssertTrue(blockLabel.contains(block.kind == .focus ? "Focus" : "Rest"))
                XCTAssertTrue(blockLabel.contains(block.note))
                XCTAssertTrue(blockLabel.contains(CurrentWeekScheduleState.timeRange(start: block.startMinute, end: block.endMinute)))
                XCTAssertTrue(blockLabel.hasSuffix(", \(meaning)"), "\(block.note) at \(now): \(blockLabel)")
            }
            XCTAssertTrue(state.dayAccessibilityLabel(state.days[5]).contains("Not tracked"))
        }
    }

    func testNativeStickyAxesAndTodayRepositionWhilePreservingOrdinaryRefresh() throws {
        let state = try read(CurrentWeekScheduleFixture.makeService(rootURL: newRoot(), scenario: .todayWithBlocks))
        let view = CurrentWeekScheduleScrollView(frame: CGRect(x: 0, y: 0, width: 650, height: 680))
        view.update(state: state, todayRequest: 0, colorScheme: .light)
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.scrollView.hasHorizontalScroller)
        XCTAssertTrue(view.scrollView.hasVerticalScroller)
        XCTAssertEqual(view.headerClip.frame.minY, 0)
        XCTAssertEqual(view.axisClip.frame.minX, 0)
        let initial = view.scrollView.contentView.bounds.origin
        XCTAssertGreaterThan(initial.y, 0)
        view.scrollView.contentView.scroll(to: CGPoint(x: 240, y: 980))
        view.scrollView.reflectScrolledClipView(view.scrollView.contentView)
        let scrolled = view.scrollView.contentView.bounds.origin
        XCTAssertEqual(view.headerClip.subviews[0].frame.minX, -scrolled.x)
        XCTAssertEqual(view.axisClip.subviews[0].frame.minY, -scrolled.y)
        XCTAssertEqual(view.headerClip.frame.minY, 0)
        XCTAssertEqual(view.axisClip.frame.minX, 0)
        view.update(state: state, todayRequest: 0, colorScheme: .light)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.scrollView.contentView.bounds.origin, scrolled)
        view.update(state: state, todayRequest: 1, colorScheme: .light)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.scrollView.contentView.bounds.origin, initial)

        view.frame.size.width = 1_200
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.scrollView.documentView!.frame.width, view.scrollView.contentSize.width, accuracy: 0.01)
        XCTAssertEqual(view.headerClip.subviews[0].frame.width, view.scrollView.documentView!.frame.width)
    }

    func testOffscreenFixtureRenderingShowsBlocksAndKeepsThemInsideTodayColumn() throws {
        let withBlocks = try read(CurrentWeekScheduleFixture.makeService(rootURL: newRoot(), scenario: .todayWithBlocks))
        let withoutBlocks = try read(CurrentWeekScheduleFixture.makeService(rootURL: newRoot(), scenario: .todayWithoutBlocks))
        for width: CGFloat in [650, 1_200] {
            let baseline = try render(withoutBlocks, width: width)
            let rendered = try render(withBlocks, width: width)
            let scaleX = CGFloat(rendered.bitmap.pixelsWide) / width
            let scaleY = CGFloat(rendered.bitmap.pixelsHigh) / 680
            let layout = CurrentWeekScheduleLayout(viewport: rendered.viewport)
            let left = CurrentWeekScheduleLayout.axisWidth + CGFloat(withBlocks.todayIndex) * layout.dayWidth - rendered.origin.x
            let right = left + layout.dayWidth
            var changed = 0
            var outsideColumn = 0
            for x in stride(from: 0, to: rendered.bitmap.pixelsWide, by: 3) {
                for y in stride(from: Int(CurrentWeekScheduleLayout.headerHeight * scaleY), to: rendered.bitmap.pixelsHigh, by: 3) {
                    guard let a = baseline.bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                          let b = rendered.bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                    let delta = abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent)
                    if delta > 0.12 {
                        changed += 1
                        if CGFloat(x) / scaleX < left - 1 || CGFloat(x) / scaleX > right + 1 { outsideColumn += 1 }
                    }
                }
            }
            XCTAssertGreaterThan(changed, 100, "Persisted Focus/Rest must produce visible tokens at width \(width)")
            XCTAssertEqual(outsideColumn, 0, "Today's plan must not draw into adjacent dates or the sticky axis")
            // Review evidence only; the app and all fixture windows stay hidden.
            let path = URL(fileURLWithPath: "/private/tmp/gentle-loop-a05-canvas-\(Int(width)).png")
            try rendered.bitmap.representation(using: .png, properties: [:])?.write(to: path)
        }
    }

    func testProductionPageRendersOffscreenThroughItsPersistedReadPath() async throws {
        let service = try CurrentWeekScheduleFixture.makeService(rootURL: newRoot(), scenario: .todayWithBlocks)
        for width: CGFloat in [664, 1_200] {
            let page = CurrentWeekScheduleView(service: service, timeZoneIdentifier: CurrentWeekScheduleFixture.timeZone.identifier,
                                               now: CurrentWeekScheduleFixture.now)
            let host = NSHostingView(rootView: page)
            host.frame = CGRect(x: 0, y: 0, width: width, height: 850)
            let window = OffscreenWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let scrollViews = descendants(host).compactMap { $0 as? CurrentWeekScheduleScrollView }
            XCTAssertEqual(scrollViews.count, 1, "The production page must finish its persisted read and render the real current-week canvas")
            let bitmap = try XCTUnwrap(host.offscreenBitmap(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/private/tmp/gentle-loop-a05-full-page-\(Int(width)).png"))
        }
    }

    #endif

    private func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }

    private func render(_ state: CurrentWeekScheduleState, width: CGFloat) throws -> (bitmap: NSBitmapImageRep, origin: CGPoint, viewport: CGSize) {
        let view = CurrentWeekScheduleScrollView(frame: CGRect(x: 0, y: 0, width: width, height: 680))
        let window = OffscreenWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        view.update(state: state, todayRequest: 0, colorScheme: .light)
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.offscreenBitmap(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return (bitmap, view.scrollView.contentView.bounds.origin, view.scrollView.contentSize)
    }

    private func read(_ service: PlanCommandService, now: Date? = nil) throws -> CurrentWeekScheduleState {
        try CurrentWeekScheduleState.load(service: service, now: now ?? iso("2026-08-26T19:22:00Z"),
                                          timeZone: TimeZone(identifier: "America/Vancouver")!)
    }
    private func newRoot() -> URL {
        let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a05-test-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func emptyService() -> PlanCommandService {
        PlanCommandService(store: FileSelectedDayPlanStore(rootURL: newRoot()), workdayProvider: FullWorkday())
    }
    private func iso(_ string: String) -> Date { ISO8601DateFormatter().date(from: string)! }
}

private struct FullWorkday: SelectedDayPlanWorkdayProviding {
    func workday(for date: SelectedDayPlanDate) throws -> SelectedDayPlanWorkday {
        SelectedDayPlanWorkday(isEnabled: true, startMinute: 0, endMinute: 1_440)
    }
}
private struct FailingStore: SelectedDayPlanStoring {
    func load(for date: SelectedDayPlanDate) throws -> SelectedDayPlan? { throw SelectedDayPlanStoreError.lockFailure }
    @discardableResult
    func replace(_ plan: SelectedDayPlan, expectedRevision: Int, validating validate: @escaping @Sendable (SelectedDayPlan) throws -> Void) throws -> SelectedDayPlan {
        XCTFail("Read-only projection must never write")
        throw SelectedDayPlanStoreError.lockFailure
    }
}
