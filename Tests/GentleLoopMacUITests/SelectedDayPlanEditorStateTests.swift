import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M2 selected-day plan editor state")
struct SelectedDayPlanEditorStateTests {
    @Test("An empty Workday click creates a 15-minute untyped draft")
    func emptyClickCreatesUntypedDraft() {
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        var state = SelectedDayPlanEditorState(
            plan: .empty(for: date),
            workday: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 9 * 60,
                endMinute: 20 * 60
            )
        )

        let created = state.createDraft(
            at: 10 * 60,
            id: UUID(
                uuidString: "00000000-0000-0000-0000-000000000201"
            )!
        )

        #expect(created)
        #expect(state.draft?.kind == nil)
        #expect(state.draft?.startMinute == 10 * 60)
        #expect(state.draft?.endMinute == 10 * 60 + 15)
        #expect(!state.canSave)
    }

    @Test("An explicit current-minute target creates exactly through the next grid boundary")
    func explicitCurrentMinuteTargetUsesExactEnd() {
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 10)

        for startMinute in [9 * 60 + 4, 9 * 60 + 12] {
            var state = SelectedDayPlanEditorState(
                plan: .empty(for: date),
                workday: SelectedDayPlanWorkday(
                    isEnabled: true,
                    startMinute: 9 * 60,
                    endMinute: 17 * 60
                )
            )

            let created = state.createDraft(
                at: startMinute,
                endingAt: 9 * 60 + 15
            )

            #expect(created)
            #expect(state.draft?.kind == nil)
            #expect(state.draft?.startMinute == startMinute)
            #expect(state.draft?.endMinute == 9 * 60 + 15)
        }
    }

    @Test("An explicit current-minute target shorter than three minutes is unavailable")
    func explicitCurrentMinuteTargetRejectsTwoMinutes() {
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        var state = SelectedDayPlanEditorState(
            plan: .empty(for: date),
            workday: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 9 * 60,
                endMinute: 17 * 60
            )
        )

        let created = state.createDraft(
            at: 9 * 60 + 13,
            endingAt: 9 * 60 + 15
        )

        #expect(!created)
        #expect(state.draft == nil)
    }

    @Test("A three-to-fourteen-minute gap becomes a complete untyped draft")
    func shortCreatableGapIsFilled() {
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        var state = SelectedDayPlanEditorState(
            plan: .empty(for: date),
            workday: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 10 * 60,
                endMinute: 10 * 60 + 10
            )
        )

        let created = state.createDraft(at: 10 * 60)

        #expect(created)
        #expect(state.draft?.endMinute == 10 * 60 + 10)
    }

    @Test("A gap shorter than three minutes cannot create a draft")
    func tooShortGapCannotCreateDraft() {
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        var state = SelectedDayPlanEditorState(
            plan: .empty(for: date),
            workday: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 10 * 60,
                endMinute: 10 * 60 + 2
            )
        )

        let created = state.createDraft(at: 10 * 60)

        #expect(!created)
        #expect(state.draft == nil)

        let occupiedAfterTwoMinutes = SelectedDayPlanBlock(
            id: UUID(), kind: .focus,
            startMinute: 10 * 60 + 2, endMinute: 10 * 60 + 17,
            note: "Following block"
        )
        state = SelectedDayPlanEditorState(
            plan: SelectedDayPlan(
                date: date, revision: 0, blocks: [occupiedAfterTwoMinutes]
            ),
            workday: SelectedDayPlanWorkday(
                isEnabled: true, startMinute: 10 * 60, endMinute: 10 * 60 + 30
            )
        )
        let shortGapCreated = state.createDraft(at: 10 * 60)
        #expect(!shortGapCreated)
        #expect(state.draft == nil)
    }

    @Test("Selecting a block type enables the explicit Save boundary")
    func selectingDraftKindEnablesSave() {
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        var state = SelectedDayPlanEditorState(
            plan: .empty(for: date),
            workday: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 9 * 60,
                endMinute: 20 * 60
            )
        )
        _ = state.createDraft(at: 10 * 60)

        state.setDraftKind(.focus)

        #expect(state.draft?.kind == .focus)
        #expect(state.canSave)
    }

    @Test("A selected-day editor draft retains reminder policy and Grace values")
    func draftRetainsPolicyAndGrace() {
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        var state = SelectedDayPlanEditorState(
            plan: .empty(for: date),
            workday: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 9 * 60,
                endMinute: 20 * 60
            ),
            draft: .init(
                id: UUID(),
                kind: .rest,
                startMinute: 10 * 60,
                endMinute: 10 * 60 + 15,
                note: "Break",
                startPolicyOverride: .askFirst,
                askFirstGraceOverride: 5 * 60
            )
        )

        state.setDraftKind(.rest)

        #expect(state.draft?.startPolicyOverride == .askFirst)
        #expect(state.draft?.askFirstGraceOverride == TimeInterval(5 * 60))
    }

    @Test("A save-ready draft preserves deferred policy and Grace through the plan authority")
    func saveReadyDraftPreservesDeferredValuesThroughAuthority() throws {
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let state = SelectedDayPlanEditorState(
            plan: .empty(for: date),
            workday: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 9 * 60,
                endMinute: 20 * 60
            ),
            draft: .init(
                id: UUID(),
                kind: .focus,
                startMinute: 10 * 60,
                endMinute: 10 * 60 + 15,
                note: "Preserve hidden values",
                startPolicyOverride: .askFirst,
                askFirstGraceOverride: 5 * 60
            )
        )

        let block = try #require(state.blockForSave())

        let root = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-editor-save-\(UUID())",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let workday = SelectedDayPlanWorkday(
            isEnabled: true,
            startMinute: 9 * 60,
            endMinute: 20 * 60
        )
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            )
        )
        _ = try service.save(
            blocks: [block],
            for: date,
            expectedRevision: 0,
            within: workday
        )
        let reloaded = try service.load(for: date)

        #expect(reloaded.blocks == [block])
        #expect(reloaded.blocks.first?.startPolicyOverride == .askFirst)
        #expect(reloaded.blocks.first?.askFirstGraceOverride == TimeInterval(5 * 60))
    }

    @Test("An off-grid available gap begins at the preceding block end")
    func offGridGapCanCreateDraftAtBlockEnd() {
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let preceding = SelectedDayPlanBlock(
            id: UUID(),
            kind: .focus,
            startMinute: 9 * 60,
            endMinute: 9 * 60 + 7,
            note: "Off grid"
        )
        var state = SelectedDayPlanEditorState(
            plan: SelectedDayPlan(date: date, revision: 0, blocks: [preceding]),
            workday: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 9 * 60,
                endMinute: 9 * 60 + 17
            )
        )

        let created = state.createDraft(at: 9 * 60 + 7)
        #expect(created)
        #expect(state.draft?.startMinute == 9 * 60 + 7)
        #expect(state.draft?.endMinute == 9 * 60 + 17)
    }

    @Test("The inspector accepts minute-precise valid times but rejects collisions")
    func draftTimesRespectTheSelectedDayConstraints() {
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let existing = SelectedDayPlanBlock(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000202")!,
            kind: .rest,
            startMinute: 10 * 60 + 10,
            endMinute: 10 * 60 + 20,
            note: "Break"
        )
        var state = SelectedDayPlanEditorState(
            plan: SelectedDayPlan(date: date, revision: 0, blocks: [existing]),
            workday: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 9 * 60,
                endMinute: 20 * 60
            )
        )
        _ = state.createDraft(at: 9 * 60 + 30)

        let minutePreciseUpdate = state.setDraftTimes(
            startMinute: 9 * 60 + 31,
            endMinute: 9 * 60 + 34
        )
        #expect(minutePreciseUpdate)
        #expect(state.draft?.startMinute == 9 * 60 + 31)
        #expect(state.draft?.endMinute == 9 * 60 + 34)
        let collisionUpdate = state.setDraftTimes(
            startMinute: 10 * 60 + 9,
            endMinute: 10 * 60 + 15
        )
        #expect(!collisionUpdate)
        #expect(state.draft?.startMinute == 9 * 60 + 31)
        #expect(state.validateDraftTimes(
            startMinute: 10 * 60 + 9,
            endMinute: 10 * 60 + 15
        ) == .overlap)
        #expect(state.validateDraftTimes(
            startMinute: 10 * 60,
            endMinute: 10 * 60
        ) == .invalidRange)
        #expect(state.validateDraftTimes(
            startMinute: 9 * 60 + 31,
            endMinute: 9 * 60 + 33
        ) == .durationBelowMinimum)
        #expect(state.validateDraftTimes(
            startMinute: 8 * 60 + 59,
            endMinute: 9 * 60 + 4
        ) == .outsideWorkday)
    }

    @Test("Cancel removes an unpersisted draft without changing its plan")
    func cancelDiscardsOnlyTheDraft() {
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let plan = SelectedDayPlan.empty(for: date)
        var state = SelectedDayPlanEditorState(
            plan: plan,
            workday: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 9 * 60,
                endMinute: 20 * 60
            )
        )
        _ = state.createDraft(at: 10 * 60)

        state.discardDraft()

        #expect(state.draft == nil)
        #expect(state.plan == plan)
    }

    @Test("The production Schedule route does not use the M1 fixture")
    func productionRouteUsesSelectedDayEditor() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Apps/GentleLoopMac/Sources/GentleLoopMacUI/Views/TodayWindowView.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        #expect(source.contains("CurrentWeekScheduleView("))
        #expect(!source.contains("SchedulePreviewView(state: .m1Fixture())"))

        let scheduleSourceURL = sourceURL
            .deletingLastPathComponent()
            .appending(path: "CurrentWeekScheduleView.swift")
        let scheduleSource = try String(
            contentsOf: scheduleSourceURL,
            encoding: .utf8
        )
        #expect(scheduleSource.contains("PlanCommandService"))
        #expect(scheduleSource.contains("ScheduleBlockInspectorView"))
        #expect(!scheduleSource.contains("Workday Settings"))

        let appSourceURL = sourceURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "GentleLoopMac/App/GentleLoopApp.swift")
        let appSource = try String(contentsOf: appSourceURL, encoding: .utf8)
        // The M3 onboarding deferral moved main-window routing into
        // AppPresentationPolicy; the app entry delegates to it.
        #expect(appSource.contains(
            "initialDestination: AppPresentationPolicy\n"
            + "                    .mainWindowInitialDestination("
        ))
        #expect(
            AppPresentationPolicy.mainWindowInitialDestination(
                fixtureHost: .schedule
            ) == .schedule
        )
        #expect(!appSource.contains("SchedulePreviewView("))
    }

    @Test("The retained M2 fixture keeps its original Weekly adapter")
    func productionRouteUsesWeeklyPlanAdapter() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Apps/GentleLoopMac/Sources/GentleLoopMacUI/Views/SelectedDayScheduleView.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        #expect(source.contains("weeklyCanvas"))
        #expect(source.contains("weeklyPlans"))
        #expect(source.contains("Workday Settings"))
        #expect(source.contains("ScrollView(.vertical)"))
        #expect(source.contains("ScrollView(.horizontal)"))
        #expect(source.contains("TimelineView(.periodic"))
        #expect(source.contains("nextMinuteBoundary"))
        #expect(source.contains("refreshScheduleForClockTick"))
        #expect(source.contains("draftIsReadOnly"))
        #expect(source.contains("pendingRestoration"))
        #expect(source.contains("SelectedDayPlanDeletionReceipt"))
        #expect(source.contains("pendingDeletionIsReadOnly"))
        #expect(source.contains("undoBlockIsReadOnly"))
        #expect(source.contains("service.restore"))
        #expect(source.contains("Cancel it before switching"))
        #expect(source.contains("currentLocalDate()"))
        #expect(source.contains("SelectedDayPlanWeeklyTimeline.startMinute"))
        #expect(source.contains("SelectedDayPlanWeeklyTimeline.endMinute"))
        #expect(source.contains("weeklyTimeRanges"))
        #expect(source.contains("throughMinute"))
        #expect(source.contains("let canCreateHere"))
        #expect(source.contains("creationRanges.filter"))
        #expect(source.contains("sticky left time axis"))
        #expect(!source.contains("workdayLabel(rule)"))
    }

    @Test("A Sunday remains inside its fixed Monday-through-Sunday Weekly grid")
    func sundayUsesTheContainingMondayThroughSundayWeek() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Vancouver"))
        let sunday = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 26, hour: 14
        )))

        let week = ScheduleWeek.mondayThroughSunday(
            containing: sunday,
            calendar: calendar
        )

        #expect(week.count == 7)
        #expect(calendar.dateComponents([.month, .day], from: week.first!) == DateComponents(month: 7, day: 20))
        #expect(calendar.dateComponents([.month, .day], from: week.last!) == DateComponents(month: 7, day: 26))
    }

    @Test("Schedule preview keeps its persistent fixture store independent")
    func schedulePreviewUsesDedicatedFixtureStore() throws {
        let scriptURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "script/build_and_run.sh")
        let script = try String(contentsOf: scriptURL, encoding: .utf8)

        #expect(script.contains(
            "SCHEDULE_FIXTURE_STORE=\"/private/tmp/gentle-loop-founder-schedule-preview\""
        ))
        #expect(script.contains(
            "--gl-temporary-store \"$SCHEDULE_FIXTURE_STORE\""
        ))
    }

    @Test("Dense canvas scale keeps every short adjacent block selectable")
    func denseCanvasScaleAvoidsShortBlockOverlap() {
        for duration in [3, 6, 10, 11] {
            let points = SelectedDayPlanCanvasLayout.pointsPerMinute(
                for: [duration, duration]
            )
            #expect(
                Double(duration) * points
                    >= SelectedDayPlanCanvasLayout.minimumInteractiveHeight
            )
        }
        #expect(
            SelectedDayPlanCanvasLayout.pointsPerMinute(for: [15])
                == SelectedDayPlanCanvasLayout.ordinaryPointsPerMinute
        )
    }

    @Test("External insertion and removal of a three-minute block keep noon at the viewport top")
    func liveWeekScalePreservesVisibleTime() {
        let ordinary = SelectedDayPlanCanvasLayout.pointsPerMinute(for: [15])
        let dense = SelectedDayPlanCanvasLayout.pointsPerMinute(for: [15, 3])
        // 77 pt header; noon is 1,152 pt into the ordinary grid or 4,320 pt into the dense grid.
        var viewport = SelectedDayScheduleViewport()
        _ = viewport.update(.init(top: 1_229, height: 2_382, viewportHeight: 500))
        viewport.preserveTopMinute(from: ordinary, to: dense, headerHeight: 77)
        let beforeResize = viewport.update(.init(top: 1_229, height: 2_382, viewportHeight: 500))
        #expect(beforeResize == nil)
        let enlarged = viewport.update(.init(top: 1_229, height: 8_718, viewportHeight: 500))
        #expect(enlarged == 4_397)
        _ = viewport.update(.init(top: 4_397, height: 8_718, viewportHeight: 500))
        viewport.preserveTopMinute(from: dense, to: ordinary, headerHeight: 77)
        let reduced = viewport.update(.init(top: 1_882, height: 2_382, viewportHeight: 500))
        #expect(reduced == 1_229)
        let settled = viewport.update(.init(top: 1_229, height: 2_382, viewportHeight: 500))
        #expect(settled == nil)
    }

    @Test("A rescaled week keeps its header in place and clamps late hours to the document end")
    func liveWeekScaleRespectsScrollBounds() {
        var viewport = SelectedDayScheduleViewport()
        _ = viewport.update(.init(top: 40, height: 2_382, viewportHeight: 500))
        viewport.preserveTopMinute(from: 1.6, to: 6, headerHeight: 77)
        let header = viewport.update(.init(top: 40, height: 8_718, viewportHeight: 500))
        #expect(header == nil)
        _ = viewport.update(.init(top: 8_177, height: 8_718, viewportHeight: 500))
        viewport.preserveTopMinute(from: 6, to: 1.6, headerHeight: 77)
        let nearEnd = viewport.update(.init(top: 1_882, height: 2_382, viewportHeight: 500))
        #expect(nearEnd == 1_882)
    }

    @Test("Full-day Weekly timeline separates editable and read-only time")
    func fullDayTimelineAvailabilityMatchesWorkdayAndPastTime() {
        // Typed minutes: sums of literals inside #expect are slow to type-check.
        func m(_ hour: Int, _ minute: Int) -> Int { hour * 60 + minute }
        let workday = SelectedDayPlanWorkday(
            isEnabled: true, startMinute: m(9, 7), endMinute: m(19, 53)
        )

        #expect(SelectedDayPlanWeeklyTimeline.startMinute == 0)
        #expect(SelectedDayPlanWeeklyTimeline.endMinute == m(24, 0))
        #expect(
            SelectedDayPlanWeeklyTimeline.availability(
                at: m(9, 6), workday: workday, editability: .editable
            ) == .outsideWorkday
        )
        #expect(
            SelectedDayPlanWeeklyTimeline.availability(
                at: m(9, 7), workday: workday, editability: .editable
            ) == .editable
        )
        #expect(
            SelectedDayPlanWeeklyTimeline.availability(
                at: m(19, 53), workday: workday, editability: .editable
            ) == .outsideWorkday
        )
        #expect(
            SelectedDayPlanWeeklyTimeline.availability(
                at: m(14, 0), workday: workday,
                editability: .elapsedToday(throughMinute: m(14, 18))
            ) == .pastTime
        )
        #expect(
            SelectedDayPlanWeeklyTimeline.availability(
                at: m(14, 30), workday: workday,
                editability: .elapsedToday(throughMinute: m(14, 18))
            ) == .editable
        )
        let ranges = SelectedDayPlanWeeklyTimeline.timeRanges(
            workday: workday,
            editability: .elapsedToday(throughMinute: m(14, 18)),
            additionalBoundaries: [m(14, 18)]
        )
        #expect(ranges.contains(
            .init(startMinute: m(9, 0), endMinute: m(9, 7))
        ))
        #expect(ranges.contains(
            .init(startMinute: m(9, 7), endMinute: m(9, 15))
        ))
        #expect(ranges.contains(
            .init(startMinute: m(14, 15), endMinute: m(14, 18))
        ))
        #expect(ranges.contains(
            .init(startMinute: m(14, 18), endMinute: m(14, 30))
        ))
        #expect(ranges.contains(
            .init(startMinute: m(19, 45), endMinute: m(19, 53))
        ))
        #expect(ranges.contains(
            .init(startMinute: m(19, 53), endMinute: m(20, 0))
        ))
        let creationRanges = SelectedDayPlanWeeklyTimeline.creationRanges(
            starts: [m(9, 7), m(9, 22), m(9, 37), m(14, 18)],
            endingAt: m(19, 53)
        )
        #expect(creationRanges.contains(
            .init(startMinute: m(9, 7), endMinute: m(9, 22))
        ))
        #expect(creationRanges.contains(
            .init(startMinute: m(9, 22), endMinute: m(9, 37))
        ))
        let finalCreationRange = SelectedDayPlanWeeklyTimeline.TimeRange(
            startMinute: m(14, 18), endMinute: m(19, 53)
        )
        #expect(creationRanges.last == finalCreationRange)

        // The periodic canvas refresh re-reads editability. Advancing by one
        // minute therefore splits the exact newly elapsed minute rather than
        // leaving the old 15-minute white region clickable.
        let nextMinuteRanges = SelectedDayPlanWeeklyTimeline.timeRanges(
            workday: workday,
            editability: .elapsedToday(throughMinute: m(14, 19))
        )
        #expect(nextMinuteRanges.contains(
            .init(startMinute: m(14, 15), endMinute: m(14, 19))
        ))
        #expect(nextMinuteRanges.contains(
            .init(startMinute: m(14, 19), endMinute: m(14, 30))
        ))
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try! #require(TimeZone(identifier: "UTC"))
        let openedAt = utc.date(from: DateComponents(
            year: 2026, month: 8, day: 15, hour: 20, minute: 56, second: 45
        ))!
        let refreshAt = SelectedDayPlanWeeklyTimeline.nextMinuteBoundary(
            after: openedAt, calendar: utc
        )
        #expect(refreshAt == utc.date(from: DateComponents(
            year: 2026, month: 8, day: 15, hour: 20, minute: 57
        )))
        #expect(
            SelectedDayPlanWeeklyTimeline.availability(
                at: m(12, 0),
                workday: SelectedDayPlanWorkday(
                    isEnabled: false, startMinute: 0, endMinute: 0
                ),
                editability: .editable
            ) == .notWorkingDay
        )
    }
}
