#if DEBUG
import AppKit
import SwiftUI
import Vision
import XCTest

import GentleLoopCore
import GentleLoopDesign
@testable import GentleLoopMacUI

/// The menu-bar panel's plan layout: the plan projection, the card and list
/// copy, which controls step back to links, the store's plan read, and
/// mounted production-view renders. Injected state only; no app launch and
/// no window ordered onto the desktop.
@MainActor
final class PanelPlanOutlookTests: XCTestCase {
    private let zone = TimeZone(identifier: "UTC")!
    private let day = SelectedDayPlanDate(year: 2026, month: 12, day: 10)
    private let nextDay = SelectedDayPlanDate(year: 2026, month: 12, day: 11)

    /// 13:00–14:00 Focus, 14:00–14:15 Rest, 14:15–15:15 Focus, 15:15–15:25 Rest.
    private var todayPlan: SelectedDayPlan {
        // Stored out of order on purpose: the panel sorts by start.
        SelectedDayPlan(date: day, revision: 1, blocks: [
            block(.focus, 855, 915),
            block(.focus, 780, 840),
            block(.rest, 915, 925),
            block(.rest, 840, 855),
        ])
    }

    private var tomorrowPlan: SelectedDayPlan {
        SelectedDayPlan(date: nextDay, revision: 1, blocks: [
            block(.rest, 660, 675),
            block(.focus, 540, 600),
        ])
    }

    private func block(_ kind: SelectedDayPlanBlockKind, _ start: Int, _ end: Int) -> SelectedDayPlanBlock {
        SelectedDayPlanBlock(id: UUID(), kind: kind, startMinute: start, endMinute: end, note: "Fixture")
    }

    private func at(_ hour: Int, _ minute: Int, day: Int = 10) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private func outlook(at date: Date, today: SelectedDayPlan? = nil) -> PanelPlanOutlook {
        PanelPlanOutlook.make(today: today ?? todayPlan, tomorrow: tomorrowPlan, now: date, timeZone: zone)
    }

    // MARK: Projection

    func testFixturePlanIsTheFourBlocksInOrder() {
        let segments = PanelPlanOutlook.segments(of: todayPlan, timeZone: zone)
        XCTAssertEqual(segments.map(\.kind), [.focus, .rest, .focus, .rest])
        XCTAssertEqual(segments.map(\.startsAt), [at(13, 0), at(14, 0), at(14, 15), at(15, 15)])
        XCTAssertEqual(segments.last?.endsAt, at(15, 25))
    }

    func testInsideABlockListsTheBlocksAfterIt() {
        let plan = outlook(at: at(13, 59))
        XCTAssertEqual(plan.moment, .inBlock(.init(kind: .focus, startsAt: at(13, 0), endsAt: at(14, 0))))
        XCTAssertEqual(plan.upcoming.map(\.startsAt), [at(14, 0), at(14, 15), at(15, 15)])
        XCTAssertNil(plan.tomorrowFirst)
        // The card shows the Focus in progress: the list starts with the Rest.
        XCTAssertEqual(plan.listedSegments(currentCardShows: .focus).map(\.startsAt), [at(14, 0), at(14, 15)])
        // A manual timer, or a Focus running on while the Rest's Ask waits,
        // keeps the planned block in the list.
        XCTAssertEqual(plan.listedSegments(currentCardShows: nil).map(\.startsAt), [at(13, 0), at(14, 0)])
        XCTAssertEqual(
            outlook(at: at(14, 1)).listedSegments(currentCardShows: .focus).map(\.startsAt),
            [at(14, 0), at(14, 15)]
        )
    }

    func testBetweenBlocksIsFreeUntilTheNextStart() {
        let plan = outlook(at: at(12, 35))
        XCTAssertEqual(plan.moment, .free(until: at(13, 0)))
        XCTAssertEqual(plan.listedSegments(currentCardShows: nil).map(\.startsAt), [at(13, 0), at(14, 0)])
    }

    func testABlockEndingNowIsNoLongerCurrent() {
        XCTAssertEqual(
            outlook(at: at(14, 0)).moment,
            .inBlock(.init(kind: .rest, startsAt: at(14, 0), endsAt: at(14, 15)))
        )
    }

    func testAfterTheLastBlockTheDayIsDoneAndTomorrowsFirstBlockShows() {
        let plan = outlook(at: at(18, 10))
        XCTAssertEqual(plan.moment, .dayDone(lastEndedAt: at(15, 25)))
        XCTAssertEqual(plan.upcoming, [])
        XCTAssertEqual(plan.tomorrowFirst, .init(kind: .focus, startsAt: at(9, 0, day: 11), endsAt: at(10, 0, day: 11)))
        XCTAssertNil(
            PanelPlanOutlook.make(today: todayPlan, tomorrow: nil, now: at(18, 10), timeZone: zone).tomorrowFirst
        )
    }

    func testAnEmptyDayHasNoPlan() {
        let plan = outlook(at: at(10, 0), today: .empty(for: day))
        XCTAssertEqual(plan.moment, .noPlan)
        XCTAssertEqual(plan.upcoming, [])
        XCTAssertNil(plan.tomorrowFirst)
    }

    // MARK: Controls

    func testManualStartsStepBackToLinksUnlessNothingIsPlanned() {
        let manual: [StatusControl] = [.startFocus, .startRest]
        let inBlock = outlook(at: at(13, 59))
        XCTAssertEqual(StatusPopoverView.splitControls(manual, phase: .focus, context: .schedule, plan: inBlock).primary, [])
        // A planned Focus in progress offers only the manual Rest, and a
        // planned Rest only the manual Focus.
        XCTAssertEqual(StatusPopoverView.splitControls(manual, phase: .focus, context: .schedule, plan: inBlock).manual,
                       [.startRest])
        XCTAssertEqual(StatusPopoverView.splitControls(manual, phase: .rest, context: .schedule, plan: inBlock).manual,
                       [.startFocus])
        XCTAssertEqual(StatusPopoverView.splitControls(manual, phase: .ready, plan: outlook(at: at(12, 35))).manual, manual)
        XCTAssertEqual(StatusPopoverView.splitControls(manual, phase: .ready, plan: outlook(at: at(18, 10))).manual, manual)

        let empty = outlook(at: at(10, 0), today: .empty(for: day))
        XCTAssertEqual(StatusPopoverView.splitControls(manual, phase: .ready, plan: empty).primary, manual)
        XCTAssertEqual(StatusPopoverView.splitControls(manual, phase: .ready, plan: empty).manual, [])

        // A manual timer's own controls and an Ask's answers stay buttons.
        let running: [StatusControl] = [.endFocus, .startRest]
        XCTAssertEqual(StatusPopoverView.splitControls(running, phase: .focus, plan: inBlock).primary, [.endFocus])
        let asked: [StatusControl] = [.beginScheduled, .snoozeSchedule, .skipSchedule]
        XCTAssertEqual(StatusPopoverView.splitControls(asked, phase: .breakPending, plan: inBlock).primary, asked)
    }

    // MARK: Card and list copy

    func testScheduledFocusCardAndUpNextList() {
        let view = panel(.scheduledFocus(remaining: 60, nextAt: at(14, 0)), at(13, 59))
        let card = view.nowCard(outlook(at: at(13, 59)))
        XCTAssertEqual(card.eyebrow, "Now")
        XCTAssertEqual(card.title, "Focus · until \(view.formattedTime(at(14, 0)))")
        XCTAssertEqual(card.remainingMinutes, 1)
        XCTAssertEqual(card.detail, "Planned \(view.formattedTime(at(13, 0)))–\(view.formattedTime(at(14, 0)))")
        let list = view.planList(outlook(at: at(13, 59)))
        XCTAssertEqual(list?.title, "Up next")
        XCTAssertEqual(list?.segments.map(\.kind), [.rest, .focus])
        XCTAssertEqual(list?.segments.map { view.rowDetail($0) },
                       [L10n.abbreviatedMinutes(15), "until \(view.formattedTime(at(15, 15)))"])
    }

    func testManualTimerCardKeepsThePlanListed() {
        let view = panel(.manualFocus(remaining: 20 * 60, endsAt: at(13, 5)), at(12, 45))
        let plan = outlook(at: at(12, 45))
        let card = view.nowCard(plan)
        XCTAssertEqual(card.eyebrow, "Now · manual")
        XCTAssertEqual(card.title, "Focus · started manually")
        XCTAssertEqual(card.detail, "Ends at \(view.formattedTime(at(13, 5)))")
        XCTAssertNil(card.showsPlannedKind)
        XCTAssertEqual(view.planList(plan)?.title, "Your plan")
        XCTAssertEqual(view.planList(plan)?.segments.map(\.startsAt), [at(13, 0), at(14, 0)])
    }

    func testReadyCardsFollowThePlan() {
        let free = panel(.ready, at(12, 35))
        let freeCard = free.nowCard(outlook(at: at(12, 35)))
        XCTAssertEqual(freeCard.title, "Free time · until \(free.formattedTime(at(13, 0)))")
        XCTAssertEqual(freeCard.remainingMinutes, 25)
        XCTAssertEqual(freeCard.remainingUnit, "min until Focus")

        let unstarted = panel(.ready, at(13, 10))
        let card = unstarted.nowCard(outlook(at: at(13, 10)))
        XCTAssertEqual(card.title, "Focus · planned until \(unstarted.formattedTime(at(14, 0)))")
        XCTAssertEqual(card.detail, "Not started")
        XCTAssertEqual(unstarted.planList(outlook(at: at(13, 10)))?.segments.first?.startsAt, at(14, 0))

        let done = panel(.ready, at(18, 10))
        XCTAssertEqual(done.nowCard(outlook(at: at(18, 10))).title, "Today's plan is done")
        XCTAssertEqual(done.nowCard(outlook(at: at(18, 10))).detail,
                       "Last block ended at \(done.formattedTime(at(15, 25)))")
        XCTAssertEqual(done.planList(outlook(at: at(18, 10))),
                       PanelPlanList(title: "Tomorrow", segments: [.init(kind: .focus, startsAt: at(9, 0, day: 11),
                                                                         endsAt: at(10, 0, day: 11))]))

        let empty = outlook(at: at(10, 0), today: .empty(for: day))
        XCTAssertEqual(panel(.ready, at(10, 0)).nowCard(empty).title, "No plan for today")
        XCTAssertNil(panel(.ready, at(10, 0)).planList(empty))
    }

    func testABlockRunningPastItsPlannedEndSaysWhenItReallyEnds() {
        // The 2:00–2:15 Rest was extended to 2:20.
        let view = panel(.scheduledRest(remaining: 8 * 60, nextAt: at(14, 20)), at(14, 12))
        let card = view.nowCard(outlook(at: at(14, 12)))
        XCTAssertEqual(card.title, "Rest · until \(view.formattedTime(at(14, 20)))")
        XCTAssertEqual(card.detail, "Ends at \(view.formattedTime(at(14, 20))) · planned "
                       + "\(view.formattedTime(at(14, 0)))–\(view.formattedTime(at(14, 15)))")

        // Past the planned end, the line still says when the Rest ends.
        let later = panel(.scheduledRest(remaining: 4 * 60, nextAt: at(14, 20)), at(14, 16))
        XCTAssertEqual(later.nowCard(outlook(at: at(14, 16))).detail, "Ends at \(later.formattedTime(at(14, 20)))")
        XCTAssertEqual(later.planList(outlook(at: at(14, 16)))?.segments.first?.startsAt, at(14, 15))
    }

    func testABlockRunningOnWhileTheNextAskWaitsSaysSo() {
        // The 2:00 Rest asks first and has no answer yet; the Focus runs on.
        let view = panel(.scheduledFocus(remaining: 0, nextAt: at(14, 0)), at(14, 5))
        let card = view.nowCard(outlook(at: at(14, 5)))
        XCTAssertEqual(card.title, "Focus · continuing")
        XCTAssertNil(card.remainingMinutes)
        XCTAssertEqual(card.detail, "Rest from \(view.formattedTime(at(14, 0))) is waiting to start")
        XCTAssertEqual(view.planList(outlook(at: at(14, 5)))?.segments.map(\.startsAt), [at(14, 0), at(14, 15)])
    }

    func testAPlannedBlockNotStartedSaysWhenRemindersArePaused() {
        let now = at(13, 10), zone = zone
        let pause = RemindersPausedTodayStore(
            load: { nil }, save: { _ in }, remove: {}, now: { now }, dayTimeZone: { zone }
        )
        pause.pauseToday()
        let view = StatusPopoverView(
            state: state(.ready), ambientSnapshot: ambient, send: { _ in },
            showsFounderBadgeForTesting: true, remindersPause: pause, planOutlook: outlook(at: at(13, 10))
        )
        XCTAssertEqual(view.nowCard(outlook(at: at(13, 10))).detail, "Not started · reminders paused for today")
    }

    func testManualTimerDuringAPlannedBlockListsThatBlockFirst() {
        let view = panel(.manualFocus(remaining: 10 * 60, endsAt: at(13, 40)), at(13, 30))
        XCTAssertEqual(view.planList(outlook(at: at(13, 30)))?.title, "Your plan")
        XCTAssertEqual(view.planList(outlook(at: at(13, 30)))?.segments.map(\.startsAt), [at(13, 0), at(14, 0)])
    }

    func testLastBlockInProgressSaysNothingMoreIsPlanned() {
        let view = panel(.scheduledRest(remaining: 5 * 60, nextAt: at(15, 25)), at(15, 20))
        XCTAssertEqual(view.planList(outlook(at: at(15, 20)))?.segments, [])
    }

    func testPausedPanelKeepsItsEarlierLayout() {
        XCTAssertNil(panel(.paused, at(13, 59)).displayedPlan)
        XCTAssertNotNil(panel(.ready, at(13, 59)).displayedPlan)
        XCTAssertNil(StatusPopoverView(state: state(.ready), ambientSnapshot: ambient, send: { _ in }).displayedPlan)
    }

    // MARK: Store

    func testStoreReadsTodayAndTomorrowFromThePlanAuthority() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gentle-loop-panel-plan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let planStore = FileSelectedDayPlanStore(rootURL: root)
        try planStore.replace(todayPlan, expectedRevision: 0)
        try planStore.replace(tomorrowPlan, expectedRevision: 0)
        let service = PlanCommandService(store: planStore, workdayProvider: FixtureWorkday())

        func makeStore(at date: Date, service: PlanCommandService?) throws -> GentleLoopAppStore {
            let reading = ClockReading(wallTime: date, continuousTime: .init(scopeID: UUID(), seconds: 100))
            return GentleLoopAppStore(
                sessionState: SessionState(activeIntent: nil, automation: .running, completedIntents: [],
                                           routineCompletedFocusCount: 0, commandResultsByID: [:]),
                timeline: try TodayTimelineSeedFactory.empty(at: date, timeZone: zone),
                timeZone: zone, clock: { reading }, configuration: .fresh(makeID: UUID.init),
                planCommandService: service, makeID: UUID.init
            )
        }

        let unwired = try makeStore(at: at(13, 59), service: nil)
        unwired.refreshPanelPlans()
        XCTAssertNil(unwired.planOutlook())

        // A render never reads the plan itself: until the scheduled read
        // has run, the panel keeps its earlier layout.
        let store = try makeStore(at: at(13, 59), service: service)
        XCTAssertNil(store.planOutlook())
        await Task.yield()
        for _ in 0..<20 where store.planOutlook() == nil { await Task.yield() }
        XCTAssertEqual(store.planOutlook(), outlook(at: at(13, 59)))
        // Today's Planned row shows the same blocks.
        XCTAssertEqual(
            store.today().timeline.segments(in: .planned).map(\.start),
            [at(13, 59), at(14, 0), at(14, 15), at(15, 15)]
        )

        let evening = try makeStore(at: at(18, 10), service: service)
        evening.refreshPanelPlans()
        XCTAssertEqual(evening.planOutlook()?.tomorrowFirst?.startsAt, at(9, 0, day: 11))
    }

    // MARK: Rendering

    func testPanelRendersEachPlanState() async throws {
        let cases: [(String, Fixture, Date, SelectedDayPlan?, [String], [String])] = [
            ("in-block", .scheduledFocus(remaining: 60, nextAt: at(14, 0)), at(13, 59), nil,
             ["Now", "Up next", "Rest", "Start rest"], ["Free time", "Start focus right away"]),
            ("between-blocks", .ready, at(12, 35), nil,
             ["Free time", "25", "min until Focus", "Nothing planned right now", "Up next",
              "Start focus right away", "Start rest"], ["Your plan"]),
            ("manual-timer", .manualFocus(remaining: 20 * 60, endsAt: at(13, 5)), at(12, 45), nil,
             ["manual", "started manually", "Your plan", "End Focus", "Start rest"], []),
            ("day-done", .ready, at(18, 10), nil,
             ["Today's plan is done", "Tomorrow", "Focus"], ["Up next"]),
            ("no-plan", .ready, at(10, 0), .empty(for: day),
             ["No plan for today", "Start focus right away"], ["Up next", "Tomorrow"]),
        ]
        for (name, fixture, date, today, expected, absent) in cases {
            let view = panel(fixture, date, plan: outlook(at: date, today: today))
            let text = try await renderText(view, name: name)
            for item in expected {
                XCTAssertTrue(text.contains(item), "\(name) is missing \(item): \(text)")
            }
            for item in absent {
                XCTAssertFalse(text.contains(item), "\(name) shows \(item): \(text)")
            }
        }
    }

    // MARK: Fixtures

    private enum Fixture {
        case ready
        case paused
        case scheduledFocus(remaining: Int, nextAt: Date)
        case scheduledRest(remaining: Int, nextAt: Date)
        case manualFocus(remaining: Int, endsAt: Date)
    }

    private struct FixtureWorkday: SelectedDayPlanWorkdayProviding {
        func workday(for date: SelectedDayPlanDate) throws -> SelectedDayPlanWorkday {
            .init(isEnabled: true, startMinute: 0, endMinute: 1_440)
        }
    }

    private var ambient: AmbientSnapshot {
        AmbientSnapshotResolver.resolve(at: at(13, 59), timeZone: zone)
    }

    private func state(_ fixture: Fixture) -> StatusPopoverViewState {
        let summary = TodaySummary(activeUseSeconds: 3 * 3600, breakScreenSeconds: 1500,
                                   awaySeconds: 2400, unknownSeconds: 0)
        let phase: StatusPhase
        var remaining = 0
        var transition: StatusTransition?
        var context: StatusContext = .none
        var controls: [StatusControl] = [.startFocus, .startRest]
        switch fixture {
        case .ready:
            phase = .ready
        case .paused:
            phase = .paused
            controls = [.resume, .startFocus, .startRest]
        case let .scheduledFocus(seconds, nextAt):
            phase = .focus; remaining = seconds; context = .schedule
            transition = .init(at: nextAt, destination: .rest, plannedDurationSeconds: 900)
        case let .scheduledRest(seconds, nextAt):
            phase = .rest; remaining = seconds; context = .schedule
            transition = .init(at: nextAt, destination: .end, plannedDurationSeconds: nil)
        case let .manualFocus(seconds, endsAt):
            phase = .focus; remaining = seconds; context = .manual
            transition = .init(at: endsAt, destination: .rest, plannedDurationSeconds: 300)
            controls = [.endFocus, .startRest]
        }
        return StatusPopoverViewState(
            phase: phase, remainingSeconds: remaining, nextTransition: transition, context: context,
            controls: controls, todaySummary: summary, timeZoneIdentifier: zone.identifier, isPreview: false
        )
    }

    private func panel(_ fixture: Fixture, _ date: Date, plan: PanelPlanOutlook? = nil) -> StatusPopoverView {
        StatusPopoverView(
            state: state(fixture), ambientSnapshot: ambient, send: { _ in },
            showsFounderBadgeForTesting: true, planOutlook: plan ?? outlook(at: date)
        )
    }

    private func renderText(_ content: StatusPopoverView, name: String) async throws -> String {
        _ = NSApplication.shared
        let width: CGFloat = 370, height: CGFloat = 640
        let host = NSHostingView(rootView:
            content
                .frame(width: width, height: height, alignment: .top)
                .environment(\.colorScheme, .light)
                .environment(\.locale, Locale(identifier: "en_US"))
                .environment(\.controlActiveState, .active)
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
            .appendingPathComponent("gentle-loop-panel-plan-render")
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
        print("Panel plan capture \(name): \(output.path) :: \(text)")
        return text
    }
}
#endif
