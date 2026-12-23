import Foundation
import Testing

@testable import GentleLoopMacUI

@Suite("Localization")
struct LocalizationTests {
    private let english = Locale(identifier: "en")

    @Test("English resources load from the SwiftPM module bundle")
    func englishResourcesLoadFromModuleBundle() throws {
        let resourceURL = try #require(
            GentleLoopLocalization.bundle.url(
                forResource: "en",
                withExtension: "lproj"
            )
        )

        #expect(resourceURL.lastPathComponent == "en.lproj")
        #expect(
            GentleLoopLocalization.string(
                "today.workday.title",
                locale: english
            ) == "Your workday"
        )
    }

    @Test("Minute counts use English plural rules")
    func remainingMinutesArePluralized() {
        #expect(
            GentleLoopLocalization.remainingMinutes(
                1,
                locale: english
            ) == "1 minute remaining"
        )
        #expect(
            GentleLoopLocalization.remainingMinutes(
                2,
                locale: english
            ) == "2 minutes remaining"
        )
        #expect(
            GentleLoopLocalization.accessibilityRemainingMinutes(
                phaseKey: "phase.focus",
                minutes: 1,
                locale: english
            ) == "Focus, 1 minute remaining"
        )
        #expect(
            GentleLoopLocalization.compactRemainingMinutes(
                phaseKey: "phase.rest",
                minutes: 12,
                locale: english
            ) == "Rest 12m"
        )
    }

    @Test("Ready names when the first focus begins")
    func readyFirstFocusCopy() {
        #expect(
            GentleLoopLocalization.format(
                "onboarding.ready.first_transition",
                locale: english,
                arguments: [50]
            ) == "Finish Setup begins the first focus; rest follows in 50 minutes."
        )
        #expect(
            GentleLoopLocalization.format(
                "onboarding.ready.first_transition_at_workday_start",
                locale: english,
                arguments: ["Monday 9:00 AM"]
            ) == "Your first focus begins when your workday starts (Monday 9:00 AM)."
        )
        #expect(
            OnboardingFirstFocus.atFinish.readyLine(
                focusMinutes: 50,
                locale: english
            ) == "Finish Setup begins the first focus; rest follows in 50 minutes."
        )
        // The date is named too, so a start more than a week away cannot
        // read as the coming weekday.
        let later = OnboardingFirstFocus.atWorkdayStart(
            Date(timeIntervalSince1970: 986_400),
            timeZoneIdentifier: "GMT"
        ).readyLine(focusMinutes: 50, locale: english)
        #expect(later.hasPrefix("Your first focus begins when your workday starts (Monday, January 12"))
        #expect(later.contains("10:00"))
        #expect(later.hasSuffix(").") && !later.contains("rest follows"))
    }

    @Test("Compact durations are composed through localized formats")
    func compactDurationsAreLocalized() {
        #expect(
            GentleLoopLocalization.compactDuration(
                seconds: 0,
                locale: english
            ) == "0m"
        )
        #expect(
            GentleLoopLocalization.compactDuration(
                seconds: 3_600,
                locale: english
            ) == "1h"
        )
        #expect(
            GentleLoopLocalization.compactDuration(
                seconds: 5_460,
                locale: english
            ) == "1h 31m"
        )
    }

    @Test("Settings counts use localized plural forms")
    func settingsCountsAreLocalized() {
        #expect(
            GentleLoopLocalization.focusIntervals(
                1,
                locale: english
            ) == "1 focus interval"
        )
        #expect(
            GentleLoopLocalization.focusIntervals(
                2,
                locale: english
            ) == "2 focus intervals"
        )
        #expect(
            GentleLoopLocalization.seconds(
                1,
                locale: english
            ) == "1 second"
        )
        #expect(
            GentleLoopLocalization.seconds(
                30,
                locale: english
            ) == "30 seconds"
        )
    }

    @Test("Schedule times are independent from today’s DST offset")
    func scheduleTimesUseStableWallClockFormatting() {
        #expect(
            GentleLoopConfigurationPresentation.timeLabel(
                for: 2 * 60 + 30,
                locale: english
            ) == "2:30 AM"
        )
        #expect(
            GentleLoopConfigurationPresentation.timeLabel(
                for: 14 * 60 + 30,
                locale: english
            ) == "2:30 PM"
        )
    }

    @Test("Schedule accessibility labels include their context")
    func scheduleAccessibilityLabelsIncludeContext() {
        #expect(
            GentleLoopLocalization.format(
                "schedule.workday.field.accessibility",
                locale: english,
                arguments: ["Monday", "Start"]
            ) == "Monday, Start"
        )
        #expect(
            GentleLoopLocalization.format(
                "schedule.rule.focus.title",
                locale: english,
                arguments: [2]
            ) == "Focus interval 2"
        )
    }

    @Test("Every view localization key has an English value")
    func viewKeysHaveEnglishValues() {
        let keys = [
            "accessibility.phase.minutes_remaining",
            "app.name",
            "common.cancel",
            "common.done",
            "common.ok",
            "control.end_focus",
            "control.end_rest",
            "control.begin_break_anyway",
            "control.pause",
            "control.resume",
            "control.start_focus",
            "control.start_rest",
            "duration.compact.hours",
            "duration.compact.hours_minutes",
            "duration.compact.minutes",
            "duration.minutes.abbreviated",
            "duration.minutes.remaining",
            "duration.minutes.remaining.unit",
            "duration.minutes.unit.short",
            "phase.focus",
            "phase.focus_pending",
            "phase.paused",
            "phase.ready",
            "phase.reminders_paused",
            "phase.rest",
            "popover.open_app",
            "popover.open_settings",
            "popover.quit",
            "reminder.action.continue",
            "reminder.action.message",
            "reminder.action.skip_next",
            "reminder.action.start_next",
            "reminder.action.title",
            "reminder.empty",
            "reminder.final.message",
            "reminder.final.title",
            "reminder.heads_up.message",
            "reminder.heads_up.title",
            "reminder.transition.pointer_tip",
            "notification.schedule.focus.body",
            "notification.schedule.focus.title",
            "notification.schedule.rest.body",
            "notification.schedule.rest.title",
            "nav.schedule",
            "nav.insights",
            "nav.today",
            "history.deleted.resume",
            "history.deleted.status",
            "history.deleted.title",
            "insights.breaks.completed",
            "insights.breaks.extended",
            "insights.breaks.skipped",
            "insights.breaks.snoozed",
            "insights.definition.active",
            "insights.definition.away",
            "insights.definition.break",
            "insights.definition.overlays",
            "insights.definition.unknown",
            "insights.definitions",
            "insights.definitions.title",
            "insights.delete.action",
            "insights.delete.confirm",
            "insights.delete.message",
            "insights.delete.title",
            "insights.export",
            "insights.export.category.intent",
            "insights.export.category.observed",
            "insights.export.category.outcomes",
            "insights.export.category.windows",
            "insights.export.choose",
            "insights.export.error.title",
            "insights.export.preview.count",
            "insights.export.preview.destination",
            "insights.export.preview.includes",
            "insights.export.preview.title",
            "insights.focus_split",
            "insights.intent_overlays",
            "insights.intent_overlays.help",
            "insights.longest_active",
            "insights.median_focus",
            "insights.more_actions",
            "insights.no_data",
            "insights.no_recorded_data",
            "insights.no_work_window",
            "insights.observed_partition",
            "insights.observed_partition.help",
            "insights.overlay.active",
            "insights.overlay.active_without_presentation",
            "insights.overlay.away",
            "insights.overlay.away_overlap",
            "insights.overlay.presented",
            "insights.rest_split",
            "insights.retention",
            "insights.retention.30_days",
            "insights.retention.90_days",
            "insights.retention.forever",
            "insights.retention.one_year",
            "insights.subtitle",
            "insights.title",
            "insights.trend.accessibility",
            "insights.trend.help",
            "insights.trend.median_focus",
            "insights.trend.title",
            "preview.data",
            "preview.data.uppercase",
            "schedule.add",
            "schedule.add_focus",
            "schedule.add_rest",
            "schedule.delete",
            "schedule.duration",
            "schedule.end",
            "schedule.enabled",
            "schedule.grace",
            "schedule.no_rules",
            "schedule.policy",
            "schedule.policy.auto_start",
            "schedule.policy.notify",
            "schedule.recurring",
            "schedule.recurring.help",
            "schedule.rest",
            "schedule.rule.focus.title",
            "schedule.rule.rest.title",
            "schedule.start",
            "schedule.subtitle",
            "schedule.title",
            "schedule.type",
            "schedule.weekdays",
            "schedule.workdays",
            "schedule.workday.field.accessibility",
            "schedule.workdays.help",
            "settings.ambience_privacy",
            "settings.appearance",
            "settings.cadence",
            "settings.cadence.subtitle",
            "settings.error.invalid_cadence",
            "settings.error.invalid_protection",
            "settings.error.conflict",
            "settings.error.invalid_schedule",
            "settings.error.invalid_workday",
            "settings.error.outside_work_window",
            "settings.error.save_failed",
            "settings.error.schedule_overlap",
            "settings.daylight_current",
            "settings.focus",
            "settings.foundation_notice",
            "settings.focus_intervals.count",
            "settings.general",
            "settings.heads_up",
            "settings.long_rest",
            "settings.long_rest_after",
            "settings.protection",
            "settings.protection.add",
            "settings.protection.away",
            "settings.protection.bundle_only",
            "settings.protection.conditional",
            "settings.protection.conditional_disabled",
            "settings.protection.exclusions",
            "settings.protection.exclusions_detail",
            "settings.protection.exclusions_empty",
            "settings.protection.idle",
            "settings.protection.idle_detail",
            "settings.protection.no_apps",
            "settings.protection.refresh",
            "settings.protection.remove",
            "settings.protection.running_apps",
            "settings.protection.shortcut_disabled",
            "settings.save",
            "settings.saved",
            "settings.scene",
            "settings.seconds.count",
            "settings.short_rest",
            "settings.title",
            "status.automatic_reminders_off",
            "status.manual_pause",
            "status.menu.compact_remaining",
            "status.no_active_phase",
            "status.outside_work_hours",
            "status.popover.accessibility",
            "status.resume_when_ready",
            "status.routine_focus",
            "status.scheduled_phase",
            "status.start_gently",
            "status.start_interval",
            "status.started_manually",
            "status.take_your_time",
            "protection.delay.blocked",
            "protection.delay.reevaluate",
            "protection.delay.unknown",
            "protection.reason.conditional_blocked",
            "protection.reason.excluded_app",
            "protection.reason.frontmost_unavailable",
            "protection.reason.signal_stale",
            "protection.reason.signals_unavailable",
            "summary.active_use",
            "summary.away",
            "summary.break_screen",
            "summary.separator",
            "summary.today",
            "summary.unknown",
            "timeline.active_use",
            "timeline.away",
            "timeline.break_screen",
            "timeline.elapsed_totals",
            "timeline.elapsed_totals.accessibility",
            "timeline.observed",
            "timeline.planned",
            "timeline.planned_focus",
            "timeline.planned_rest",
            "timeline.scheduled_suffix",
            "timeline.segment_description",
            "timeline.time_range",
            "timeline.unknown",
            "timeline.upcoming",
            "timeline.upcoming.accessibility",
            "today.paused_headline",
            "today.ready_headline",
            "today.selected.accessibility",
            "today.title",
            "today.workday.subtitle",
            "today.workday.title",
            "transition.focus_at",
            "transition.rest_at",
            "transition.rest_at_with_duration",
            "window.fixture.title",
        ]

        for key in keys {
            #expect(
                GentleLoopLocalization.string(key, locale: english) != key,
                "Missing English localization for \(key)"
            )
        }
    }
}
