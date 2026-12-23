import Foundation

import GentleLoopCore
import GentleLoopDesign

public enum AccessibilityID {
    public static let statusItem = "gl.status-item"
    public static let popoverRoot = "gl.popover.root"
    public static let popoverPhase = "gl.popover.phase"
    public static let popoverFounderBadge = "gl.popover.founder-badge"
    public static let todayAppName = "gl.today.app-name"
    public static let promptFounderTag = "gl.prompt.founder"
    public static let popoverEndTime = "gl.popover.end-time"
    public static let popoverContext = "gl.popover.context"
    public static let popoverNowCard = "gl.popover.now"
    public static let popoverPlanList = "gl.popover.plan-list"
    public static let popoverPlanRow = "gl.popover.plan-row"
    public static let popoverManualActions = "gl.popover.manual-actions"
    public static let popoverPause = "gl.popover.pause"
    public static let popoverResume = "gl.popover.resume"
    public static let popoverStartFocus = "gl.popover.start-focus"
    public static let popoverStartRest = "gl.popover.start-rest"
    public static let popoverShowBreak = "gl.popover.show-break"
    public static let popoverEndFocus = "gl.popover.end-focus"
    public static let popoverEndRest = "gl.popover.end-rest"
    public static let popoverOpenMain = "gl.popover.open-main"
    public static let popoverSettings = "gl.popover.settings"
    public static let popoverQuit = "gl.popover.quit"
    public static let todayRoot = "gl.today.root"
    public static let todayPlannedLane = "gl.today.planned-lane"
    public static let todayObservedLane = "gl.today.observed-lane"
    public static let todayNextEvent = "gl.today.next-event"
    public static let todayShowBreak = "gl.today.show-break"
    public static let todayDefinitions = "gl.today.definitions"
    public static let navToday = "gl.nav.today"
    public static let navSchedule = "gl.nav.schedule"
    public static let navInsights = "gl.nav.insights"
    public static let navSettings = "gl.nav.settings"
    public static let insightsRoot = "gl.insights.root"
    public static let insightsDefinitions = "gl.insights.definitions"
    public static let insightsExport = "gl.insights.export"
    public static let insightsRetention = "gl.insights.retention"
    public static let insightsDelete = "gl.insights.delete"

    public static func insightsRetentionOption(
        _ policy: HistoryRetentionPolicy
    ) -> String {
        "gl.insights.retention.\(policy.rawValue)"
    }
    public static let breakRoot = "gl.break.root"
    public static let breakPhase = "gl.break.phase"
    public static let breakRemaining = "gl.break.remaining"
    public static let breakGuidance = "gl.break.guidance"
    public static let breakExtended = "gl.break.extended"
    public static let breakEnd = "gl.break.end"
    public static let breakEmergencyEnd = "gl.break.emergency-end"
    public static let breakExtend = "gl.break.extend"
    public static let breakPause = "gl.break.pause"
    public static let breakFocusNow = "gl.break.focus-now"
    public static let breakSwitchOnScreen = "gl.break.switch-on-screen"
    public static let breakEscapeCard = "gl.break.escape-card"
    public static let breakEscapeCardConfirm =
        "gl.break.escape-card.confirm"
    public static let breakEscapeCardCancel =
        "gl.break.escape-card.cancel"
    public static let breakSecondaryHint = "gl.break.secondary-hint"

    public static func breakExtendMinutes(_ minutes: Int) -> String {
        "gl.break.extend.\(minutes)"
    }
    public static let onboardingRoot = "gl.onboarding.root"
    public static let onboardingContinue = "gl.onboarding.continue"
    public static let onboardingFinish = "gl.onboarding.finish"
    public static let scheduleRoot = "gl.schedule.root"
    public static let scheduleAdd = "gl.schedule.add"
    public static let scheduleFeedback = "gl.schedule.feedback"
    public static let scheduleSave = "gl.schedule.save"
    public static let schedulePreviewRoot = "gl.schedule.preview.root"
    public static let schedulePreviewEditor = "gl.schedule.preview.editor"
    public static let settingsAppearance = "gl.settings.appearance"
    public static let settingsIconStyle = "gl.settings.icon-style"

    public static func settingsIconStyleOption(
        _ style: GentleLoopIconStyle
    ) -> String {
        "gl.settings.icon-style.\(style.rawValue)"
    }
    public static let settingsSave = "gl.settings.save"
    public static let settingsSupportPreview =
        "gl.settings.support-preview"
    public static let settingsSupportPreviewContent =
        "gl.settings.support-preview-content"
    public static let settingsReset = "gl.settings.reset-gentle-loop"
    public static let settingsProtectionSave =
        "gl.settings.protection.save"
    public static let protectionDelay = "gl.protection.delay"
    public static let protectionSuppression =
        "gl.protection.suppression"
    public static let protectionSuppressionDismiss =
        "gl.protection.suppression.dismiss"
    public static func scheduleWorkday(_ weekday: Weekday) -> String {
        "gl.schedule.workday.\(weekday.rawValue)"
    }

    public static func scheduleRule(_ id: UUID) -> String {
        "gl.schedule.rule.\(id)"
    }

    public static func schedulePreviewWorkday(
        _ weekday: Weekday
    ) -> String {
        "gl.schedule.preview.workday.\(weekday.rawValue)"
    }

    public static func schedulePreviewSlot(
        _ weekday: Weekday,
        minute: Int
    ) -> String {
        "gl.schedule.preview.slot.\(weekday.rawValue).\(minute)"
    }

    public static func popoverControl(
        _ control: StatusControl
    ) -> String {
        "gl.popover.\(controlSuffix(control))"
    }

    public static func todayControl(
        _ control: StatusControl
    ) -> String {
        "gl.today.\(controlSuffix(control))"
    }

    public static var v1AutomationContract: [String] {
        [
            statusItem,
            popoverRoot,
            popoverPhase,
            popoverEndTime,
            popoverContext,
            popoverOpenMain,
            popoverSettings,
            popoverQuit,
            todayRoot,
            todayPlannedLane,
            todayObservedLane,
            todayNextEvent,
            todayDefinitions,
            navToday,
            navSchedule,
            navInsights,
            navSettings,
            insightsRoot,
            insightsDefinitions,
            insightsExport,
            insightsRetention,
            insightsDelete,
            breakRoot,
            breakPhase,
            breakRemaining,
            breakGuidance,
            breakExtended,
            breakEnd,
            breakEmergencyEnd,
            breakExtend,
            breakPause,
            breakFocusNow,
            breakSwitchOnScreen,
            breakEscapeCard,
            breakEscapeCardConfirm,
            breakEscapeCardCancel,
            breakSecondaryHint,
            breakExtendMinutes(1),
            breakExtendMinutes(5),
            onboardingRoot,
            onboardingContinue,
            onboardingFinish,
            scheduleRoot,
            scheduleAdd,
            scheduleFeedback,
            scheduleSave,
            settingsSave,
            settingsSupportPreview,
            settingsSupportPreviewContent,
            settingsReset,
            settingsProtectionSave,
            protectionDelay,
            protectionSuppression,
            protectionSuppressionDismiss,
        ] + StatusControl.allCases.map(popoverControl)
            + StatusControl.allCases.map(todayControl)
            + HistoryRetentionPolicy.allCases.map(
                insightsRetentionOption
            )
    }

    private static func controlSuffix(
        _ control: StatusControl
    ) -> String {
        switch control {
        case .pause:
            "pause"
        case .resume:
            "resume"
        case .startFocus:
            "start-focus"
        case .startRest:
            "start-rest"
        case .showBreak:
            "show-break"
        case .endFocus:
            "end-focus"
        case .endRest:
            "end-rest"
        case .beginRest:
            "begin-rest"
        case .beginScheduled:
            "begin-scheduled"
        case .snooze:
            "snooze"
        case .snoozeSchedule:
            "snooze-scheduled"
        case .skip:
            "skip"
        case .skipSchedule:
            "skip-scheduled"
        case .extend:
            "extend"
        case .stopToday:
            "stop-today"
        case .continueSetup:
            "continue-setup"
        }
    }
}
