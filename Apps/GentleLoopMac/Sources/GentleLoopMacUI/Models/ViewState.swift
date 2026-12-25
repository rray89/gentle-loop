import Foundation
import GentleLoopCore
import GentleLoopDesign

public enum StatusPhase: Equatable, Hashable, Sendable {
    case ready
    case focus
    case focusPending
    case breakPending
    case rest
    case paused
}

public enum StatusContext: Equatable, Hashable, Sendable {
    case none
    case manual
    case routine
    case schedule
}

public enum StatusControl:
    CaseIterable,
    Equatable,
    Hashable,
    Sendable
{
    case pause
    case resume
    case startFocus
    case startRest
    case showBreak
    case endFocus
    case endRest
    case beginRest
    case beginScheduled
    case snooze
    case snoozeSchedule
    case skip
    case skipSchedule
    case extend
    case stopToday
    case continueSetup
}

public enum BreakGuidance: Equatable, Hashable, Sendable {
    case lookFartherAway
    case standAndReset
}

public struct BreakPresentationViewState: Equatable, Sendable {
    public let phaseID: UUID
    public let remainingSeconds: Int
    public let guidance: BreakGuidance
    public let extensionOptionsMinutes: [Int]
    public let isExtended: Bool
    public let ambientSnapshot: AmbientSnapshot
    public let isBreakPreview: Bool

    public var canExtend: Bool {
        !extensionOptionsMinutes.isEmpty
    }

    public init(
        phaseID: UUID,
        remainingSeconds: Int,
        guidance: BreakGuidance,
        extensionOptionsMinutes: [Int],
        isExtended: Bool,
        ambientSnapshot: AmbientSnapshot,
        isBreakPreview: Bool = false
    ) {
        self.phaseID = phaseID
        self.remainingSeconds = max(0, remainingSeconds)
        self.guidance = guidance
        self.extensionOptionsMinutes = extensionOptionsMinutes
        self.isExtended = isExtended
        self.ambientSnapshot = ambientSnapshot
        self.isBreakPreview = isBreakPreview
    }
}

public enum StatusTransitionDestination: Equatable, Hashable, Sendable {
    case focus
    case rest
    /// A scheduled block ends with no planned block right after it.
    case end
}

public struct StatusTransition: Equatable, Sendable {
    public let at: Date
    public let destination: StatusTransitionDestination
    public let plannedDurationSeconds: Int?

    public init(
        at: Date,
        destination: StatusTransitionDestination,
        plannedDurationSeconds: Int?
    ) {
        self.at = at
        self.destination = destination
        self.plannedDurationSeconds = plannedDurationSeconds
    }
}

public struct TodaySummary: Equatable, Sendable {
    public let activeUseSeconds: TimeInterval
    public let breakScreenSeconds: TimeInterval
    public let awaySeconds: TimeInterval
    public let unknownSeconds: TimeInterval

    public init(
        activeUseSeconds: TimeInterval,
        breakScreenSeconds: TimeInterval,
        awaySeconds: TimeInterval,
        unknownSeconds: TimeInterval
    ) {
        self.activeUseSeconds = activeUseSeconds
        self.breakScreenSeconds = breakScreenSeconds
        self.awaySeconds = awaySeconds
        self.unknownSeconds = unknownSeconds
    }
}

public struct ProtectionDelayViewState: Equatable, Sendable {
    public let confidence: RoutineProtectionConfidence
    public let reason: InterruptionProtectionReason?
    public let reevaluationAt: Date

    public init(
        confidence: RoutineProtectionConfidence,
        reason: InterruptionProtectionReason?,
        reevaluationAt: Date
    ) {
        self.confidence = confidence
        self.reason = reason
        self.reevaluationAt = reevaluationAt
    }
}

public struct StatusPopoverViewState: Equatable, Sendable {
    public let phase: StatusPhase
    public let remainingSeconds: Int
    public let nextTransition: StatusTransition?
    public let context: StatusContext
    public let controls: [StatusControl]
    public let restExtensionMinutes: Int?
    public let phaseProgress: Double?
    public let todaySummary: TodaySummary
    public let timeZoneIdentifier: String
    public let isPreview: Bool
    public let isOutsideWorkWindow: Bool
    public let showsHistoryDeletedNotice: Bool
    public let protectionDelay: ProtectionDelayViewState?
    public let protectionSuppression: ProtectionSuppressionRecord?
    /// Whether the footer offers Open Gentle Loop… and Settings…. False
    /// while the store honours only Quit, which the footer keeps.
    public let offersOpenAndSettings: Bool

    public var remainingMinutes: Int {
        guard remainingSeconds > 0 else {
            return 0
        }
        return (remainingSeconds + 59) / 60
    }

    public var transitionAt: Date? {
        nextTransition?.at
    }

    public init(
        phase: StatusPhase,
        remainingSeconds: Int,
        nextTransition: StatusTransition?,
        context: StatusContext,
        controls: [StatusControl],
        restExtensionMinutes: Int? = nil,
        phaseProgress: Double? = nil,
        todaySummary: TodaySummary,
        timeZoneIdentifier: String,
        isPreview: Bool,
        isOutsideWorkWindow: Bool = false,
        showsHistoryDeletedNotice: Bool = false,
        protectionDelay: ProtectionDelayViewState? = nil,
        protectionSuppression: ProtectionSuppressionRecord? = nil,
        offersOpenAndSettings: Bool = true
    ) {
        self.phase = phase
        self.remainingSeconds = remainingSeconds
        self.nextTransition = nextTransition
        self.context = context
        self.controls = controls
        self.restExtensionMinutes = restExtensionMinutes
        self.phaseProgress = phaseProgress.map {
            min(max($0, 0), 1)
        }
        self.todaySummary = todaySummary
        self.timeZoneIdentifier = timeZoneIdentifier
        self.isPreview = isPreview
        self.isOutsideWorkWindow = isOutsideWorkWindow
        self.showsHistoryDeletedNotice = showsHistoryDeletedNotice
        self.protectionDelay = protectionDelay
        self.protectionSuppression = protectionSuppression
        self.offersOpenAndSettings = offersOpenAndSettings
    }
}

public struct TodayWindowViewState: Equatable, Sendable {
    public let status: StatusPopoverViewState
    public let timeline: TodayTimeline
    public let ambientSnapshot: AmbientSnapshot
    /// The day as scheduled reminders run it. Today shows it in place of the
    /// two above when it is set.
    var scheduled: TodayScheduledViewState?

    public init(
        status: StatusPopoverViewState,
        timeline: TodayTimeline,
        ambientSnapshot: AmbientSnapshot
    ) {
        self.status = status
        self.timeline = timeline
        self.ambientSnapshot = ambientSnapshot
    }
}

public enum HistoryDayAvailability: Equatable, Sendable {
    case recorded
    case noRecordedData
    case noWorkWindow
}

public struct HistoryDayViewState:
    Equatable,
    Identifiable,
    Sendable
{
    public var id: String {
        localDayKey
    }

    public let localDayKey: String
    public let localDate: Date
    public let availability: HistoryDayAvailability
    public let insights: [WorkdayInsight]
    /// What scheduled breaks recorded on this day. A day scheduled breaks ran
    /// shows only this record; the planner's own records of it are not added.
    public let scheduledRecord: ScheduledHistoryDayViewState?

    public var trackedDuration: TimeInterval {
        insights.reduce(0) { $0 + $1.trackedDuration }
            + (scheduledRecord?.trackedDuration ?? 0)
    }

    public var activeUseDuration: TimeInterval {
        insights.reduce(0) { $0 + $1.activeUseDuration }
    }

    public var breakScreenVisibleDuration: TimeInterval {
        insights.reduce(0) {
            $0 + $1.breakScreenVisibleDuration
        }
    }

    public var awayDuration: TimeInterval {
        insights.reduce(0) { $0 + $1.awayDuration }
    }

    public var unknownDuration: TimeInterval {
        insights.reduce(0) { $0 + $1.unknownDuration }
    }

    public var plannedFocusActiveDuration: TimeInterval {
        insights.reduce(0) {
            $0 + $1.overlays.plannedFocusActiveDuration
        }
    }

    public var plannedFocusAwayDuration: TimeInterval {
        insights.reduce(0) {
            $0 + $1.overlays.plannedFocusAwayDuration
        }
    }

    public var plannedRestPresentedDuration: TimeInterval {
        insights.reduce(0) {
            $0 + $1.overlays.plannedRestPresentedDuration
        }
    }

    public var plannedRestActiveDuration: TimeInterval {
        insights.reduce(0) {
            $0
                + $1.overlays
                    .plannedRestActiveWithoutPresentationDuration
        }
    }

    public var plannedRestAwayDuration: TimeInterval {
        insights.reduce(0) {
            $0 + $1.overlays.plannedRestAwayOverlapDuration
        }
    }

    public var completedBreakCount: Int {
        insights.reduce(0) {
            $0 + $1.restOutcomes.completedCount
        }
    }

    public var snoozedBreakCount: Int {
        insights.reduce(0) {
            $0 + $1.restOutcomes.snoozedCount
        }
    }

    public var skippedBreakCount: Int {
        insights.reduce(0) {
            $0 + $1.restOutcomes.skippedCount
        }
    }

    public var extendedBreakCount: Int {
        insights.reduce(0) {
            $0 + $1.restOutcomes.extendedCount
        }
    }

    public var longestActiveUseDuration: TimeInterval {
        insights.map(\.longestActiveUseDuration).max() ?? 0
    }

    public var medianFocusIntervalDuration: TimeInterval? {
        let values = insights.flatMap(
            \.completedFocusIntervalDurations
        ).sorted()
        guard !values.isEmpty else {
            return nil
        }
        let middle = values.count / 2
        if values.count.isMultiple(of: 2) {
            return (values[middle - 1] + values[middle]) / 2
        }
        return values[middle]
    }

    public init(
        localDayKey: String,
        localDate: Date,
        availability: HistoryDayAvailability,
        insights: [WorkdayInsight],
        scheduledRecord: ScheduledHistoryDayViewState? = nil
    ) {
        self.localDayKey = localDayKey
        self.localDate = localDate
        self.availability = availability
        self.insights = insights
        self.scheduledRecord = scheduledRecord
    }
}

/// One day's actual time as scheduled breaks recorded it. Each duration is a
/// separate, exclusive part of the recorded time.
public struct ScheduledHistoryDayViewState: Equatable, Sendable {
    public let focusDuration: TimeInterval
    public let restDuration: TimeInterval
    /// Idle without the time reminders were paused.
    public let idleDuration: TimeInterval
    /// Idle because reminders were paused for the day.
    public let remindersPausedDuration: TimeInterval
    public let awayDuration: TimeInterval
    public let unavailableDuration: TimeInterval
    public let unknownDuration: TimeInterval
    /// Some of the day's records could not be read or have no recorded end.
    public let isIncomplete: Bool

    public var trackedDuration: TimeInterval {
        focusDuration + restDuration + idleDuration + remindersPausedDuration + awayDuration
            + unavailableDuration + unknownDuration
    }

    public init(
        focusDuration: TimeInterval,
        restDuration: TimeInterval,
        idleDuration: TimeInterval,
        remindersPausedDuration: TimeInterval = 0,
        awayDuration: TimeInterval,
        unavailableDuration: TimeInterval,
        unknownDuration: TimeInterval,
        isIncomplete: Bool
    ) {
        self.focusDuration = focusDuration
        self.restDuration = restDuration
        self.idleDuration = idleDuration
        self.remindersPausedDuration = remindersPausedDuration
        self.awayDuration = awayDuration
        self.unavailableDuration = unavailableDuration
        self.unknownDuration = unknownDuration
        self.isIncomplete = isIncomplete
    }
}

public struct InsightsViewState: Equatable, Sendable {
    public let days: [HistoryDayViewState]
    public let exportedWorkdayCount: Int
    public let suggestedFileName: String
    public let timeZoneIdentifier: String
    public let retentionPolicy: HistoryRetentionPolicy
    public let permitsLegacyHistoryManagement: Bool

    public var medianFocusIntervalDuration: TimeInterval? {
        let values = days
            .flatMap(\.insights)
            .flatMap(\.completedFocusIntervalDurations)
            .sorted()
        guard !values.isEmpty else {
            return nil
        }
        let middle = values.count / 2
        if values.count.isMultiple(of: 2) {
            return (values[middle - 1] + values[middle]) / 2
        }
        return values[middle]
    }

    public init(
        days: [HistoryDayViewState],
        exportedWorkdayCount: Int,
        suggestedFileName: String,
        timeZoneIdentifier: String,
        retentionPolicy: HistoryRetentionPolicy,
        permitsLegacyHistoryManagement: Bool = false
    ) {
        self.days = days
        self.exportedWorkdayCount = exportedWorkdayCount
        self.suggestedFileName = suggestedFileName
        self.timeZoneIdentifier = timeZoneIdentifier
        self.retentionPolicy = retentionPolicy
        self.permitsLegacyHistoryManagement = permitsLegacyHistoryManagement
    }
}
