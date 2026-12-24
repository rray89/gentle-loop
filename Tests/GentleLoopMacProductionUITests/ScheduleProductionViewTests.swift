import AppKit
import XCTest
import SwiftUI

import GentleLoopCore
@testable import GentleLoopMacUI

@MainActor
final class ScheduleProductionViewTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        #if !DEBUG
        throw XCTSkip("Schedule view hosting requires the Debug-only fixture bootstrap.")
        #endif
    }

    func testProductionSchedulePointerClickCreatesDraft() throws {
        let root = URL(
            fileURLWithPath: "/private/tmp/gentle-loop-production-ui-\(UUID())",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = UIFixtureConfiguration(
            host: .schedule, fixture: .restAfternoon,
            wallTime: fixtureWallTime,
            timeZoneIdentifier: "America/Vancouver", appearance: .light,
            temporaryStoreURL: root
        )
        let bootstrap = try AppBootstrap.make(
            configuration: .uiTest(fixture), liveClock: { fixture.clockReading },
            liveTimeZone: TimeZone(identifier: fixture.timeZoneIdentifier)!, makeID: UUID.init
        )
        let view = SelectedDayScheduleView(
            service: bootstrap.store.planCommandService,
            configuration: bootstrap.store.configuration,
            timeZone: fixture.timeZoneIdentifier,
            saveConfiguration: { try await bootstrap.store.updateConfiguration($0) },
            reloadConfiguration: { try await bootstrap.store.reloadConfigurationFromPersistence() },
            initialDate: bootstrap.store.scheduleInitialDate()
        )
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 1_512, height: 760)
        let window = NSWindow(
            contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        scrollWeeklyCanvas(to: 9 * 60, in: host)

        let before = try bitmap(for: host)
        // The canvas starts around y=195. 432 maps into the centre of its
        // first 15-minute slot, not the 24-point grid separator at y=420.
        sendPointerClick(to: window, at: NSPoint(x: 580, y: 432))
        settle(0.2) { showsDraftEditor(in: host) }
        let after = try bitmap(for: host)

        XCTAssertGreaterThan(
            differingPixels(
                from: before,
                to: after,
                xStart: before.pixelsWide * 3 / 4
            ),
            100,
            "Clicking a visible empty Schedule interval should replace the empty-state inspector with the Draft's Block editor."
        )
        XCTAssertGreaterThan(
            differingPixels(
                from: before,
                to: after,
                xEnd: before.pixelsWide * 3 / 4
            ),
            20,
            "The untyped Draft should also be visibly represented in its Weekly canvas column."
        )
        XCTAssertTrue(
            controlDescriptions(in: host).contains("button: Choose type"),
            "The production inspector should expose the untyped Draft editor after the empty-slot click."
        )
        XCTAssertEqual(
            try bootstrap.store.planCommandService?.load(
                for: fixturePlanDate
            ).blocks.count,
            0,
            "An untyped Draft must remain unpersisted until the user types it and saves."
        )
    }

    func testReturnOnEditedUntypedDraftNeverReopensDeletionUndo() throws {
        let deletedBlock = SelectedDayPlanBlock(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000002072")!,
            kind: .focus,
            startMinute: 15 * 60,
            endMinute: 15 * 60 + 15,
            note: "Delete target"
        )
        let hosted = try hostSchedule(
            fixture: .restAfternoon,
            wallTime: Date(timeIntervalSince1970: 1_784_577_900),
            seededBlocks: [deletedBlock],
            seedDeletionUndo: true
        )
        defer { try? FileManager.default.removeItem(at: hosted.root) }
        scrollWeeklyCanvas(to: 13 * 60, in: hosted.host)
        let clean = try hostSchedule(
            fixture: .restAfternoon,
            wallTime: Date(timeIntervalSince1970: 1_784_577_900)
        )
        defer { try? FileManager.default.removeItem(at: clean.root) }
        scrollWeeklyCanvas(to: 13 * 60, in: clean.host)
        let cleanInspector = try bitmap(for: clean.host)
        hosted.window.makeKeyAndOrderFront(nil)

        sendPointerClick(to: hosted.window, at: NSPoint(x: 100, y: 456))
        settle(0.2) { showsDraftEditor(in: hosted.host) }
        XCTAssertTrue(
            controlDescriptions(in: hosted.host).contains("button: Choose type"),
            "The production canvas must open a new untyped Draft before exercising Return."
        )

        let timeFields = textFields(in: hosted.host).filter {
            $0.placeholderString == "HH:MM"
        }
        XCTAssertEqual(timeFields.count, 2)
        replaceText(in: timeFields[0], with: "15:01", window: hosted.window)
        replaceText(in: timeFields[1], with: "15:18", window: hosted.window)
        let draftBeforeReturn = try bitmap(for: hosted.host)
        let planService = try XCTUnwrap(hosted.bootstrap.store.planCommandService)
        let planBeforeReturn = try planService.load(for: fixturePlanDate)

        sendKey("\r", keyCode: 36, to: hosted.window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        XCTAssertTrue(
            controlDescriptions(in: hosted.host).contains("button: Choose type"),
            "Return on a new untyped Draft must keep its inspector open until the user chooses a type or explicitly cancels."
        )
        let afterReturn = try bitmap(for: hosted.host)
        XCTAssertLessThan(
            differingPixels(
                from: draftBeforeReturn,
                to: afterReturn,
                xStart: afterReturn.pixelsWide * 3 / 4
            ),
            50,
            "Return on a new untyped Draft must not replace its inspector with deletion-restoration UI."
        )
        XCTAssertEqual(
            try planService.load(for: fixturePlanDate),
            planBeforeReturn,
            "Return on an untyped Draft must not change blocks, revision, or deletion tombstones."
        )

        sendKey("\u{1b}", keyCode: 53, to: hosted.window)
        settle(0.2) { !showsDraftEditor(in: hosted.host) }
        let afterCancel = try bitmap(for: hosted.host)
        XCTAssertLessThan(
            differingPixels(
                from: cleanInspector,
                to: afterCancel,
                xStart: cleanInspector.pixelsWide * 3 / 4
            ),
            50,
            "Starting an unrelated Draft must supersede an old immediate Undo receipt instead of leaking deletion-restoration UI after the Draft closes."
        )
        XCTAssertEqual(
            try planService.load(for: fixturePlanDate),
            planBeforeReturn,
            "Cancel must discard the untyped Draft without changing the receipt-protected persisted plan."
        )
    }

    func testProductionScheduleRefusesElapsedCurrentDaySlot() throws {
        let hosted = try hostSchedule(
            fixture: .restAfternoon,
            wallTime: fixtureWallTime
        )
        defer { try? FileManager.default.removeItem(at: hosted.root) }
        scrollWeeklyCanvas(to: 9 * 60, in: hosted.host)

        XCTAssertEqual(
            try hosted.bootstrap.store.planCommandService?.editability(
                for: fixturePlanDate
            ),
            .elapsedToday(throughMinute: 14 * 60 + 18),
            "The production Schedule fixture must use the same fixed local clock as its write authority."
        )
        // Monday is the fixed current local day. This visible 09:30 interval
        // precedes the fixed 14:18 local fixture time; Friday's corresponding
        // interval would remain editable because it is a future local date.
        // time. The mutation that must fail this test is removing the Weekly
        // canvas's past-time guard and letting this pointer event create a
        // Draft.
        sendPointerClick(to: hosted.window, at: NSPoint(x: 100, y: 432))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        XCTAssertFalse(
            controlDescriptions(in: hosted.host).contains("button: Choose type"),
            "A visible elapsed Schedule slot must remain read-only and must not open a Draft editor."
        )
        XCTAssertEqual(
            try hosted.bootstrap.store.planCommandService?.load(
                for: fixturePlanDate
            ).blocks.count,
            0,
            "Clicking elapsed time must not persist a plan mutation."
        )
    }

    func testProductionScheduleDoesNotExposeTwoMinuteGapAsEditable() throws {
        let followingBlock = SelectedDayPlanBlock(
            id: UUID(), kind: .focus,
            startMinute: 15 * 60 + 2, endMinute: 15 * 60 + 17,
            note: "After short gap"
        )
        let hosted = try hostSchedule(
            fixture: .restAfternoon,
            wallTime: fixtureWallTime,
            seededBlocks: [followingBlock]
        )
        defer { try? FileManager.default.removeItem(at: hosted.root) }
        scrollWeeklyCanvas(to: 15 * 60, in: hosted.host)

        XCTAssertFalse(
            accessibilityLabels(in: hosted.host).contains(
                "Empty interval beginning 15:00 on Mon"
            ),
            "A two-minute gap must have no editable canvas control."
        )
        XCTAssertEqual(
            try hosted.bootstrap.store.planCommandService?.load(
                for: fixturePlanDate
            ).blocks,
            [followingBlock],
            "Clicking a short unavailable gap must not write a plan."
        )
    }

    func testProductionScheduleKeepsPastWeeklyDayReadOnly() throws {
        let hosted = try hostSchedule(
            fixture: .restAfternoon,
            wallTime: Date(timeIntervalSince1970: 1_785_100_680)
        )
        defer { try? FileManager.default.removeItem(at: hosted.root) }
        scrollWeeklyCanvas(to: 9 * 60, in: hosted.host)
        let monday = SelectedDayPlanDate(year: 2026, month: 7, day: 20)

        XCTAssertEqual(
            try hosted.bootstrap.store.planCommandService?.editability(
                for: monday
            ),
            .pastDay
        )
        sendPointerClick(to: hosted.window, at: NSPoint(x: 100, y: 432))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        XCTAssertFalse(
            controlDescriptions(in: hosted.host).contains("button: Choose type"),
            "A past weekday column remains visible history but must not open a Draft editor."
        )
    }

    func testProductionBlockEditorSuppressesDeferredReminderControls() throws {
        let hosted = try hostSchedule(fixture: .restAfternoon)
        defer { try? FileManager.default.removeItem(at: hosted.root) }
        scrollWeeklyCanvas(to: 9 * 60, in: hosted.host)

        // This click opens an actual production Draft inspector, whose control
        // tree must omit deferred reminder/runtime controls.
        sendPointerClick(to: hosted.window, at: NSPoint(x: 580, y: 432))
        settle(0.5) { showsDraftEditor(in: hosted.host) }
        let controls = controlDescriptions(in: hosted.host)

        XCTAssertTrue(controls.contains("button: Choose type"))
        XCTAssertEqual(
            controls.filter { $0.hasPrefix("field:") }.count,
            3,
            "The Gate B editor exposes only Start, End, and Note fields."
        )
        XCTAssertFalse(controls.contains(where: { $0.contains("Use reminder default") }))
        XCTAssertFalse(controls.contains(where: { $0.contains("Ask-first Grace") }))
    }

    func testProductionScheduleKeepsDenseHistoricalBlocksVisible() throws {
        let dense = try renderSchedule(fixture: .focusAfternoon)
        let empty = try renderSchedule(fixture: .restAfternoon)

        XCTAssertEqual(dense.blockCount, 4)
        XCTAssertEqual(empty.blockCount, 0)
        XCTAssertGreaterThan(
            differingPixels(from: empty.bitmap, to: dense.bitmap),
            40,
            "The read-only Weekly canvas must retain dense historical blocks rather than hiding them."
        )
    }

    func testProductionScheduleVisiblyMutesElapsedCurrentDayTime() throws {
        // The shared afternoon fixture is valid from 13:02 onward. Use an
        // earlier valid current-day state with enough separation from 14:18
        // that the visual signal remains stable at both 1x and 2x backing
        // scales. Rasterize each window while it is key to avoid comparing
        // unrelated active/inactive AppKit chrome.
        let earlierToday = try hostSchedule(
            fixture: .restAfternoon,
            wallTime: Date(timeIntervalSince1970: 1_784_577_900),
            height: 1_400
        )
        defer { try? FileManager.default.removeItem(at: earlierToday.root) }
        XCTAssertEqual(
            try earlierToday.bootstrap.store.planCommandService?.editability(
                for: fixturePlanDate
            ),
            .elapsedToday(throughMinute: 13 * 60 + 5),
            "The visual comparison baseline must use the intended 13:05 local clock."
        )
        scrollWeeklyCanvas(to: 9 * 60, in: earlierToday.host)
        let earlierBitmap = try bitmap(for: earlierToday.host)
        earlierToday.window.orderOut(nil)

        let elapsedToday = try hostSchedule(
            fixture: .restAfternoon,
            wallTime: fixtureWallTime,
            height: 1_400
        )
        defer { try? FileManager.default.removeItem(at: elapsedToday.root) }
        XCTAssertEqual(
            try elapsedToday.bootstrap.store.planCommandService?.editability(
                for: fixturePlanDate
            ),
            .elapsedToday(throughMinute: 14 * 60 + 18),
            "The elapsed rendering must use the intended 14:18 local clock."
        )
        scrollWeeklyCanvas(to: 9 * 60, in: elapsedToday.host)
        let elapsedBitmap = try bitmap(for: elapsedToday.host)
        let difference = rasterDifference(
            from: earlierBitmap,
            to: elapsedBitmap
        )

        XCTAssertGreaterThan(
            difference.fraction,
            0.004,
            "The production Weekly canvas must visibly grey elapsed current-day time rather than merely rejecting its write. Changed \(difference.changed) of \(difference.sampled) backing-scale-normalized samples."
        )
    }

    func testProductionWeeklyScheduleKeepsDisabledAndEmptyDayColumnsDistinct() async throws {
        let root = URL(
            fileURLWithPath: "/private/tmp/gentle-loop-production-ui-\(UUID())",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = UIFixtureConfiguration(
            host: .schedule, fixture: .restAfternoon,
            wallTime: fixtureWallTime,
            timeZoneIdentifier: "America/Vancouver", appearance: .light,
            temporaryStoreURL: root
        )
        let bootstrap = try AppBootstrap.make(
            configuration: .uiTest(fixture), liveClock: { fixture.clockReading },
            liveTimeZone: TimeZone(identifier: fixture.timeZoneIdentifier)!, makeID: UUID.init
        )
        XCTAssertFalse(
            try XCTUnwrap(
                bootstrap.store.configuration.workdayRules.first {
                    $0.weekday == .saturday
                }
            ).enabled,
            "The founder Schedule fixture must include a visible disabled Workday column."
        )
        var draft = GentleLoopConfigurationDraft(bootstrap.store.configuration)
        let sunday = try XCTUnwrap(draft.workdays.firstIndex { $0.weekday == .sunday })
        draft.workdays[sunday].enabled = false
        try await bootstrap.store.updateConfiguration(try draft.configuration())

        let view = SelectedDayScheduleView(
            service: bootstrap.store.planCommandService,
            configuration: bootstrap.store.configuration,
            timeZone: fixture.timeZoneIdentifier,
            saveConfiguration: { try await bootstrap.store.updateConfiguration($0) },
            reloadConfiguration: { try await bootstrap.store.reloadConfigurationFromPersistence() },
            initialDate: bootstrap.store.scheduleInitialDate()
        )
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 1_512, height: 760)
        let window = NSWindow(
            contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        window.displayIfNeeded()
        host.layoutSubtreeIfNeeded()

        let disabledSunday = try bitmap(for: host)
        let enabled = try hostSchedule(fixture: .restAfternoon)
        defer { try? FileManager.default.removeItem(at: enabled.root) }
        let allEnabled = try bitmap(for: enabled.host)

        XCTAssertGreaterThan(
            differingPixels(from: allEnabled, to: disabledSunday),
            100,
            "A disabled Workday must visibly change its retained Weekly column instead of collapsing the Monday-through-Sunday grid."
        )
        XCTAssertEqual(
            try bootstrap.store.planCommandService?.load(for: fixturePlanDate).blocks,
            [],
            "This fixture keeps Monday enabled but empty, separate from the disabled Sunday column."
        )
    }

    func testTypedDraftBlocksAnotherWeeklyDayBeforeSave() throws {
        let hosted = try hostSchedule(fixture: .restAfternoon)
        defer { try? FileManager.default.removeItem(at: hosted.root) }
        scrollWeeklyCanvas(to: 9 * 60, in: hosted.host)

        // In this 1,512-point host these are Friday then Thursday. This
        // deliberately drives the real canvas rather than reaching into state.
        sendPointerClick(to: hosted.window, at: NSPoint(x: 580, y: 432))
        settle(0.15) { showsDraftEditor(in: hosted.host) }

        let typePicker = try XCTUnwrap(
            firstPopupButton(in: hosted.host),
            "Expected Type picker after production canvas click. Controls: \(controlDescriptions(in: hosted.host))"
        )
        typePicker.menu?.performActionForItem(at: 1)
        settle(0.15) { !showsDraftEditor(in: hosted.host) }

        sendPointerClick(to: hosted.window, at: NSPoint(x: 460, y: 432))
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        XCTAssertTrue(
            controlDescriptions(in: hosted.host).contains("button: Focus"),
            "A typed Draft remains open when another Weekly day is selected."
        )
        let planService = try XCTUnwrap(hosted.bootstrap.store.planCommandService)
        let friday = SelectedDayPlanDate(year: 2026, month: 7, day: 24)
        let nonFridayPlansBefore = try Dictionary(
            uniqueKeysWithValues: (20...26).filter { $0 != 24 }.map { day in
                let planDate = SelectedDayPlanDate(year: 2026, month: 7, day: day)
                return (planDate, try planService.load(for: planDate))
            }
        )

        // Save through the visible inspector after the rejected Friday click.
        // The previous routing bug changed selectedDate before rejecting that
        // click, so this is the point at which it would have written Friday's
        // draft into Thursday's persisted document.
        sendKey("\r", keyCode: 36, to: hosted.window)
        settle(0.2) { (try? planService.load(for: friday).blocks.isEmpty) == false }

        let fridayAfter = try planService.load(for: friday)
        XCTAssertEqual(
            fridayAfter.blocks.count,
            1,
            "Return triggers the focused inspector Save after the rejected cross-day click."
        )
        for (date, before) in nonFridayPlansBefore {
            let after = try planService.load(for: date)
            XCTAssertEqual(
                after.blocks,
                before.blocks,
                "A rejected cross-day selection must not write \(date.storageKey)."
            )
            XCTAssertEqual(
                after.revision,
                before.revision,
                "A rejected cross-day selection must not advance \(date.storageKey)."
            )
        }
    }

    func testProductionCanvasTransfersKeyboardFocusToDraftInspector() throws {
        let hosted = try hostSchedule(fixture: .restAfternoon)
        defer { try? FileManager.default.removeItem(at: hosted.root) }
        scrollWeeklyCanvas(to: 9 * 60, in: hosted.host)

        sendPointerClick(to: hosted.window, at: NSPoint(x: 580, y: 432))
        settle(0.5) {
            firstPopupButton(in: hosted.host).map {
                firstResponder(of: hosted.window, isWithin: $0)
            } ?? false
        }

        let typePicker = try XCTUnwrap(firstPopupButton(in: hosted.host))
        XCTAssertTrue(
            firstResponder(of: hosted.window, isWithin: typePicker),
            "Creating a Draft must transfer keyboard focus from the canvas into the Type control."
        )
    }

    private func renderSchedule(
        fixture fixtureName: UIFixtureName
    ) throws -> (pixels: (focus: Int, rest: Int), bitmap: NSBitmapImageRep, blockCount: Int) {
        try renderSchedule(fixture: fixtureName, wallTime: fixtureWallTime)
    }

    private func renderSchedule(
        fixture fixtureName: UIFixtureName,
        wallTime: Date
    ) throws -> (pixels: (focus: Int, rest: Int), bitmap: NSBitmapImageRep, blockCount: Int) {
        let root = URL(
            fileURLWithPath: "/private/tmp/gentle-loop-production-ui-\(UUID())",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = UIFixtureConfiguration(
            host: .schedule, fixture: fixtureName,
            wallTime: wallTime,
            timeZoneIdentifier: "America/Vancouver", appearance: .light,
            temporaryStoreURL: root
        )
        let bootstrap = try AppBootstrap.make(
            configuration: .uiTest(fixture), liveClock: { fixture.clockReading },
            liveTimeZone: TimeZone(identifier: fixture.timeZoneIdentifier)!, makeID: UUID.init
        )
        let view = SelectedDayScheduleView(
            service: bootstrap.store.planCommandService,
            configuration: bootstrap.store.configuration,
            timeZone: fixture.timeZoneIdentifier,
            saveConfiguration: { try await bootstrap.store.updateConfiguration($0) },
            reloadConfiguration: { try await bootstrap.store.reloadConfigurationFromPersistence() },
            initialDate: bootstrap.store.scheduleInitialDate()
        )
        let host = NSHostingView(rootView: view)
        // Dense fixture blocks begin four hours into a 6-points-per-minute
        // canvas. A full-height host renders that scrolled content instead of
        // accidentally sampling only the initial viewport.
        host.frame = NSRect(x: 0, y: 0, width: 1080, height: 4_400)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        window.displayIfNeeded()
        host.layoutSubtreeIfNeeded()

        let bitmap = try bitmap(for: host)

        let blockCount = try bootstrap.store.planCommandService?.load(
            for: fixturePlanDate
        ).blocks.count ?? 0
        return (renderedBlockPixels(in: bitmap), bitmap, blockCount)
    }

    private func hostSchedule(
        fixture fixtureName: UIFixtureName
    ) throws -> (
        root: URL,
        host: NSHostingView<SelectedDayScheduleView>,
        window: NSWindow,
        bootstrap: AppBootstrap
    ) {
        try hostSchedule(fixture: fixtureName, wallTime: fixtureWallTime)
    }

    private func hostSchedule(
        fixture fixtureName: UIFixtureName,
        wallTime: Date,
        seededBlocks: [SelectedDayPlanBlock] = [],
        seedDeletionUndo: Bool = false,
        height: CGFloat = 760
    ) throws -> (
        root: URL,
        host: NSHostingView<SelectedDayScheduleView>,
        window: NSWindow,
        bootstrap: AppBootstrap
    ) {
        #if !DEBUG
        if seedDeletionUndo {
            throw XCTSkip("Seeding deletion Undo requires the Debug-only view initializer.")
        }
        #endif
        let root = URL(
            fileURLWithPath: "/private/tmp/gentle-loop-production-ui-\(UUID())",
            isDirectory: true
        )
        let fixture = UIFixtureConfiguration(
            host: .schedule, fixture: fixtureName,
            wallTime: wallTime,
            timeZoneIdentifier: "America/Vancouver", appearance: .light,
            temporaryStoreURL: root
        )
        let bootstrap = try AppBootstrap.make(
            configuration: .uiTest(fixture), liveClock: { fixture.clockReading },
            liveTimeZone: TimeZone(identifier: fixture.timeZoneIdentifier)!, makeID: UUID.init
        )
        #if DEBUG
        var deletionUndoReceipt: SelectedDayPlanDeletionReceipt?
        var deletionUndoDay: SelectedDayPlanDate?
        #endif
        if !seededBlocks.isEmpty, let service = bootstrap.store.planCommandService {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: fixture.timeZoneIdentifier)!
            let components = calendar.dateComponents(
                [.year, .month, .day], from: bootstrap.store.scheduleInitialDate()
            )
            let date = SelectedDayPlanDate(
                year: components.year!, month: components.month!, day: components.day!
            )
            let saved = try service.save(
                blocks: seededBlocks,
                for: date,
                expectedRevision: 0,
                within: try service.workday(for: date)
            )
            #if DEBUG
            if seedDeletionUndo {
                let deletedBlock = try XCTUnwrap(seededBlocks.first)
                let deletion = try service.delete(
                    deletedBlock,
                    for: date,
                    expectedRevision: saved.revision,
                    within: try service.workday(for: date)
                )
                deletionUndoReceipt = deletion.receipt
                deletionUndoDay = date
            }
            #else
            _ = saved
            #endif
        }
        #if DEBUG
        let view = SelectedDayScheduleView(
            service: bootstrap.store.planCommandService,
            configuration: bootstrap.store.configuration,
            timeZone: fixture.timeZoneIdentifier,
            saveConfiguration: { try await bootstrap.store.updateConfiguration($0) },
            reloadConfiguration: { try await bootstrap.store.reloadConfigurationFromPersistence() },
            initialDate: bootstrap.store.scheduleInitialDate(),
            deletionUndoReceipt: deletionUndoReceipt,
            deletionUndoDay: deletionUndoDay
        )
        #else
        let view = SelectedDayScheduleView(
            service: bootstrap.store.planCommandService,
            configuration: bootstrap.store.configuration,
            timeZone: fixture.timeZoneIdentifier,
            saveConfiguration: { try await bootstrap.store.updateConfiguration($0) },
            reloadConfiguration: { try await bootstrap.store.reloadConfigurationFromPersistence() },
            initialDate: bootstrap.store.scheduleInitialDate()
        )
        #endif
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 1_512, height: height)
        let window = NSWindow(
            contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        return (root, host, window, bootstrap)
    }


    private func renderedBlockPixels(in bitmap: NSBitmapImageRep) -> (focus: Int, rest: Int) {
        var focus = 0
        var rest = 0

        for x in stride(from: 0, to: bitmap.pixelsWide, by: 8) {
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 8) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
                    continue
                }
                if color.blueComponent > color.redComponent + 0.12,
                   color.blueComponent > color.greenComponent + 0.04 {
                    focus += 1
                }
                if color.greenComponent > color.redComponent + 0.08,
                   color.greenComponent > color.blueComponent + 0.04 {
                    rest += 1
                }
            }
        }

        return (focus, rest)
    }

    /// Monday keeps the deterministic ordinary/dense fixture visible in the
    /// left edge of the fixed Monday-through-Sunday canvas. The right inspector
    /// intentionally consumes the remaining window width in this native host.
    private var fixtureWallTime: Date {
        Date(timeIntervalSince1970: 1_784_582_280)
    }

    private var fixturePlanDate: SelectedDayPlanDate {
        SelectedDayPlanDate(year: 2026, month: 7, day: 20)
    }

    private func bitmap(for host: NSHostingView<SelectedDayScheduleView>) throws -> NSBitmapImageRep {
        host.window?.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw NSError(
                domain: "ScheduleProductionViewTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The hosted production Schedule view could not be rasterized"]
            )
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    /// The production Weekly canvas now exposes 00:00–23:59. Scroll the real
    /// native vertical scroller to the enabled Workday before exercising the
    /// same pointer interactions that previously began near 08:00.
    private func scrollWeeklyCanvas(
        to minute: Int,
        in host: NSHostingView<SelectedDayScheduleView>
    ) {
        let verticalScroller = scrollViews(in: host).first {
            $0.hasVerticalScroller
                && $0.documentView?.bounds.height ?? 0 > $0.contentView.bounds.height
        }
        guard let verticalScroller else {
            XCTFail("Expected a vertically scrollable full-day Weekly canvas")
            return
        }
        let headerHeight: CGFloat = 20 + 56 + 1
        let origin = headerHeight
            + CGFloat(minute) * SelectedDayPlanCanvasLayout.ordinaryPointsPerMinute
        verticalScroller.contentView.scroll(to: NSPoint(x: 0, y: origin))
        verticalScroller.reflectScrolledClipView(verticalScroller.contentView)
        host.window?.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? []
            + view.subviews.flatMap(scrollViews(in:))
    }

    private func controlDescriptions(in view: NSView) -> [String] {
        let description: String
        switch view {
        case let button as NSButton:
            description = "button: \(button.title)"
        case let popup as NSPopUpButton:
            description = "popup: \(popup.titleOfSelectedItem ?? "")"
        case let field as NSTextField:
            description = "field: \(field.stringValue) \(field.placeholderString ?? "")"
        default:
            description = ""
        }
        return (description.isEmpty ? [] : [description])
            + view.subviews.flatMap(controlDescriptions(in:))
    }

    private func accessibilityLabels(in view: NSView) -> [String] {
        [view.accessibilityLabel()].compactMap { $0 }
            + view.subviews.flatMap(accessibilityLabels)
    }

    private func firstPopupButton(in view: NSView) -> NSPopUpButton? {
        if let popup = view as? NSPopUpButton {
            return popup
        }
        return view.subviews.lazy.compactMap {
            self.firstPopupButton(in: $0)
        }.first
    }

    private func textFields(in view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? []
            + view.subviews.flatMap(textFields(in:))
    }

    private func replaceText(
        in field: NSTextField,
        with replacement: String,
        window: NSWindow
    ) {
        XCTAssertTrue(window.makeFirstResponder(field))
        guard let editor = field.currentEditor() as? NSTextView else {
            XCTFail("Expected a field editor for \(field.placeholderString ?? field.stringValue)")
            return
        }
        editor.selectAll(nil)
        editor.insertText(replacement, replacementRange: editor.selectedRange())
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    /// Runs the main loop for the given time, then, on a machine too busy to
    /// finish the update in it, until the condition holds or ten seconds pass.
    /// The caller still asserts the result.
    private func settle(_ seconds: TimeInterval, until condition: () -> Bool) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        let limit = Date().addingTimeInterval(10)
        while !condition(), Date() < limit {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private func showsDraftEditor(in host: NSView) -> Bool {
        controlDescriptions(in: host).contains("button: Choose type")
    }

    private func firstResponder(of window: NSWindow, isWithin view: NSView) -> Bool {
        guard let responder = window.firstResponder as? NSView else { return false }
        return responder === view || responder.isDescendant(of: view) || view.isDescendant(of: responder)
    }

    private func sendPointerClick(to window: NSWindow, at point: NSPoint) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(
                NSEvent.mouseEvent(
                    with: type,
                    location: point,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: 1,
                    pressure: 1
                )!
            )
        }
    }

    private func sendKey(_ characters: String, keyCode: UInt16, to window: NSWindow) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            window.sendEvent(
                NSEvent.keyEvent(
                    with: type,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: window.windowNumber,
                    context: nil,
                    characters: type == .keyDown ? characters : "",
                    charactersIgnoringModifiers: type == .keyDown ? characters : "",
                    isARepeat: false,
                    keyCode: keyCode
                )!
            )
        }
    }

    private func differingPixels(
        from baseline: NSBitmapImageRep,
        to rendered: NSBitmapImageRep,
        xStart: Int = 0,
        xEnd: Int? = nil
    ) -> Int {
        rasterDifference(
            from: baseline,
            to: rendered,
            xStart: xStart,
            xEnd: xEnd
        ).changed
    }

    private func rasterDifference(
        from baseline: NSBitmapImageRep,
        to rendered: NSBitmapImageRep,
        xStart: Int = 0,
        xEnd: Int? = nil
    ) -> (changed: Int, sampled: Int, fraction: Double) {
        guard baseline.pixelsWide == rendered.pixelsWide,
              baseline.pixelsHigh == rendered.pixelsHigh
        else {
            return (0, 0, 0)
        }

        var count = 0
        var sampled = 0
        for x in stride(from: xStart, to: min(xEnd ?? rendered.pixelsWide, rendered.pixelsWide), by: 8) {
            for y in stride(from: 0, to: rendered.pixelsHigh, by: 8) {
                guard let before = baseline.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                      let after = rendered.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
                else {
                    continue
                }
                sampled += 1
                if abs(before.redComponent - after.redComponent) > 0.04 ||
                   abs(before.greenComponent - after.greenComponent) > 0.04 ||
                   abs(before.blueComponent - after.blueComponent) > 0.04 {
                    count += 1
                }
            }
        }
        return (
            count,
            sampled,
            sampled == 0 ? 0 : Double(count) / Double(sampled)
        )
    }
}
