import Foundation

import GentleLoopCore

public struct WorkdayConfigurationDraft:
    Equatable,
    Identifiable,
    Sendable
{
    public let id: UUID
    public let weekday: Weekday
    public var enabled: Bool
    public var startMinute: Int
    public var endMinute: Int

    private let original: WorkdayRule

    public init(_ rule: WorkdayRule) {
        id = rule.id
        weekday = rule.weekday
        enabled = rule.enabled
        startMinute = rule.localStartTime.hour * 60
            + rule.localStartTime.minute
        endMinute = rule.localEndTime.hour * 60
            + rule.localEndTime.minute
        original = rule
    }

    /// A save callback may skip an intermediate acknowledged value. Compare
    /// only authored row values with the newest known baseline, not metadata.
    func hasValueEdits(since acknowledged: WorkdayRule? = nil) -> Bool {
        let baseline: WorkdayRule
        if let acknowledged, acknowledged.id == id,
           acknowledged.revision > original.revision {
            baseline = acknowledged
        } else {
            baseline = original
        }
        return enabled != baseline.enabled
            || startMinute != baseline.localStartTime.hour * 60 + baseline.localStartTime.minute
            || endMinute != baseline.localEndTime.hour * 60 + baseline.localEndTime.minute
    }

    fileprivate func rule() -> WorkdayRule {
        let start = LocalTime(
            hour: startMinute / 60,
            minute: startMinute % 60
        )
        let end = LocalTime(
            hour: endMinute / 60,
            minute: endMinute % 60
        )
        let changed = enabled != original.enabled
            || start != original.localStartTime
            || end != original.localEndTime
        return WorkdayRule(
            id: id,
            revision: original.revision + (changed ? 1 : 0),
            weekday: weekday,
            enabled: enabled,
            localStartTime: start,
            localEndTime: end
        )
    }
}

public struct RoutineCadenceConfigurationDraft:
    Equatable,
    Sendable
{
    public var focusMinutes: Int
    public var shortRestMinutes: Int
    public var longRestMinutes: Int
    public var longRestAfterFocusCount: Int
    public var headsUpSeconds: Int

    private let original: RoutineCadence
    private let originalValues: [Int]

    public init(_ cadence: RoutineCadence) {
        focusMinutes = Int(cadence.focusDuration / 60)
        shortRestMinutes = Int(cadence.shortRestDuration / 60)
        longRestMinutes = Int(cadence.longRestDuration / 60)
        longRestAfterFocusCount = cadence.longRestAfterFocusCount
        headsUpSeconds = Int(cadence.headsUpDuration)
        original = cadence
        originalValues = [
            focusMinutes,
            shortRestMinutes,
            longRestMinutes,
            longRestAfterFocusCount,
            headsUpSeconds,
        ]
    }

    fileprivate func cadence() -> RoutineCadence {
        let values = [
            focusMinutes,
            shortRestMinutes,
            longRestMinutes,
            longRestAfterFocusCount,
            headsUpSeconds,
        ]
        guard values != originalValues else {
            return original
        }
        return RoutineCadence(
            focusDuration: TimeInterval(focusMinutes * 60),
            shortRestDuration: TimeInterval(shortRestMinutes * 60),
            longRestDuration: TimeInterval(longRestMinutes * 60),
            longRestAfterFocusCount: longRestAfterFocusCount,
            headsUpDuration: TimeInterval(headsUpSeconds)
        )
    }
}

public struct ScheduleConfigurationDraft:
    Equatable,
    Identifiable,
    Sendable
{
    public let id: UUID
    public var kind: ScheduleKind
    public var weekdays: [Weekday]
    public var startMinute: Int
    public var durationMinutes: Int
    public var enabled: Bool
    public var startPolicy: ScheduleStartPolicy
    public var graceMinutes: Int

    private let original: ScheduleRule?
    private let originalValues: Values?

    public init(_ rule: ScheduleRule) {
        id = rule.id
        kind = rule.kind
        weekdays = rule.weekdays
        startMinute = rule.localStartTime.hour * 60
            + rule.localStartTime.minute
        durationMinutes = Int(rule.duration / 60)
        enabled = rule.enabled
        startPolicy = rule.startPolicy
        graceMinutes = Int(rule.gracePeriod / 60)
        original = rule
        originalValues = Values(
            kind: kind,
            weekdays: weekdays,
            startMinute: startMinute,
            durationMinutes: durationMinutes,
            enabled: enabled,
            startPolicy: startPolicy,
            graceMinutes: graceMinutes
        )
    }

    fileprivate init(
        id: UUID,
        kind: ScheduleKind,
        weekday: Weekday,
        startMinute: Int,
        durationMinutes: Int
    ) {
        self.id = id
        self.kind = kind
        weekdays = [weekday]
        self.startMinute = startMinute
        self.durationMinutes = durationMinutes
        enabled = false
        startPolicy = .notify
        graceMinutes = 10
        original = nil
        originalValues = nil
    }

    fileprivate func rule() -> ScheduleRule {
        let values = Values(
            kind: kind,
            weekdays: weekdays,
            startMinute: startMinute,
            durationMinutes: durationMinutes,
            enabled: enabled,
            startPolicy: startPolicy,
            graceMinutes: graceMinutes
        )
        if values == originalValues, let original {
            return original
        }
        let orderedWeekdays = Weekday.allCases.filter(
            weekdays.contains
        )
        return ScheduleRule(
            id: id,
            revision: original.map { $0.revision + 1 } ?? 0,
            kind: kind,
            weekdays: orderedWeekdays,
            localStartTime: LocalTime(
                hour: startMinute / 60,
                minute: startMinute % 60
            ),
            duration: TimeInterval(durationMinutes * 60),
            enabled: enabled,
            startPolicy: startPolicy,
            gracePeriod: TimeInterval(graceMinutes * 60),
            timeZoneMode: .floatingLocal
        )
    }

    private struct Values: Equatable, Sendable {
        let kind: ScheduleKind
        let weekdays: [Weekday]
        let startMinute: Int
        let durationMinutes: Int
        let enabled: Bool
        let startPolicy: ScheduleStartPolicy
        let graceMinutes: Int
    }
}

public struct InterruptionProtectionConfigurationDraft:
    Equatable,
    Sendable
{
    public var idleThresholdMinutes: Int
    public var excludedBundleIdentifiers: [String]

    private let original: InterruptionProtectionConfiguration

    public init(_ configuration: InterruptionProtectionConfiguration) {
        idleThresholdMinutes = Int(configuration.idleThreshold / 60)
        excludedBundleIdentifiers =
            configuration.excludedBundleIdentifiers
        original = configuration
    }

    public mutating func exclude(
        bundleIdentifier: String
    ) {
        guard !excludedBundleIdentifiers.contains(bundleIdentifier)
        else {
            return
        }
        excludedBundleIdentifiers.append(bundleIdentifier)
        excludedBundleIdentifiers.sort()
    }

    public mutating func include(
        bundleIdentifier: String
    ) {
        excludedBundleIdentifiers.removeAll {
            $0 == bundleIdentifier
        }
    }

    fileprivate func configuration()
        -> InterruptionProtectionConfiguration
    {
        let candidate = InterruptionProtectionConfiguration(
            idleThreshold: TimeInterval(idleThresholdMinutes * 60),
            excludedBundleIdentifiers:
                excludedBundleIdentifiers.sorted()
        )
        return candidate == original ? original : candidate
    }
}

public struct GentleLoopConfigurationDraft: Equatable, Sendable {
    public var workdays: [WorkdayConfigurationDraft]
    public var cadence: RoutineCadenceConfigurationDraft
    public var schedules: [ScheduleConfigurationDraft]
    public var interruptionProtection:
        InterruptionProtectionConfigurationDraft
    public var breakExperience: BreakExperienceConfiguration
    public var appearance: GentleLoopAppearance
    public var iconPalette: GentleLoopRetiredIconPalette
    public var protectedApplications: [ProtectedApplicationSelection]
    /// The Settings default start policy. A configuration that never saved a
    /// choice keeps `executionPolicy == nil` until this value changes.
    public var defaultStartPolicy: SelectedDayPlanStartPolicy

    private let original: GentleLoopConfiguration

    public init(_ configuration: GentleLoopConfiguration) {
        workdays = configuration.workdayRules.map(
            WorkdayConfigurationDraft.init
        )
        cadence = RoutineCadenceConfigurationDraft(
            configuration.routineCadence
        )
        schedules = configuration.scheduleRules.map(
            ScheduleConfigurationDraft.init
        )
        interruptionProtection = InterruptionProtectionConfigurationDraft(
            configuration.interruptionProtection
        )
        breakExperience = configuration.breakExperience
        appearance = configuration.appearance
        iconPalette = configuration.iconPalette
        protectedApplications = configuration.protectedApplications
        defaultStartPolicy = configuration.defaultStartPolicy
        original = configuration
    }

    public mutating func addSchedule(
        kind: ScheduleKind,
        id: UUID
    ) {
        let workday = workdays.first(where: \.enabled)
        let weekday = workday?.weekday ?? .monday
        let durationMinutes = kind == .focus ? 50 : 10
        let startMinute: Int
        if let workday {
            let expandedEnd = workday.endMinute
                <= workday.startMinute
                ? workday.endMinute + 24 * 60
                : workday.endMinute
            let latestStart = max(
                workday.startMinute,
                expandedEnd - durationMinutes
            )
            startMinute = min(
                workday.startMinute + 60,
                latestStart
            ) % (24 * 60)
        } else {
            startMinute = 10 * 60
        }
        schedules.append(ScheduleConfigurationDraft(
            id: id,
            kind: kind,
            weekday: weekday,
            startMinute: startMinute,
            durationMinutes: durationMinutes
        ))
    }

    public func rebasingScheduleEdits(
        from base: GentleLoopConfiguration,
        onto updated: GentleLoopConfiguration
    ) -> GentleLoopConfigurationDraft {
        let baseDraft = GentleLoopConfigurationDraft(base)
        var rebased = GentleLoopConfigurationDraft(updated)
        if
            workdays != baseDraft.workdays
                || schedules != baseDraft.schedules
        {
            rebased.workdays = workdays
            rebased.schedules = schedules
        }
        return rebased
    }

    public func rebasingCadenceEdits(
        from base: GentleLoopConfiguration,
        onto updated: GentleLoopConfiguration
    ) -> GentleLoopConfigurationDraft {
        let baseDraft = GentleLoopConfigurationDraft(base)
        var rebased = GentleLoopConfigurationDraft(updated)
        rebased.applyWorkdayValues(workdays.filter { day in
            baseDraft.workdays.first(where: { $0.id == day.id }) != day
        })
        if cadence != baseDraft.cadence {
            rebased.cadence = cadence
        }
        if interruptionProtection
            != baseDraft.interruptionProtection
        {
            rebased.interruptionProtection = interruptionProtection
        }
        if protectedApplications != baseDraft.protectedApplications {
            rebased.protectedApplications = protectedApplications
        }
        if appearance != baseDraft.appearance {
            rebased.appearance = appearance
        }
        if iconPalette != baseDraft.iconPalette {
            rebased.iconPalette = iconPalette
        }
        if breakExperience != baseDraft.breakExperience {
            rebased.breakExperience = breakExperience
        }
        if defaultStartPolicy != baseDraft.defaultStartPolicy {
            rebased.defaultStartPolicy = defaultStartPolicy
        }
        return rebased
    }

    /// Keep only edited values when rebasing onto newer rule identities and
    /// revisions so a later autosave remains a valid successor.
    mutating func applyWorkdayValues(_ edited: [WorkdayConfigurationDraft]) {
        for index in workdays.indices {
            guard let day = edited.first(where: { $0.id == workdays[index].id }) else { continue }
            workdays[index].enabled = day.enabled
            workdays[index].startMinute = day.startMinute
            workdays[index].endMinute = day.endMinute
        }
    }

    public func configuration() throws -> GentleLoopConfiguration {
        let workdayRules = workdays.map { $0.rule() }
        let routineCadence = cadence.cadence()
        let scheduleRules = schedules.map { $0.rule() }
        let interruptionProtection =
            interruptionProtection.configuration()
        let executionPolicy = defaultStartPolicy == original.defaultStartPolicy
            ? original.executionPolicy
            : GentleLoopExecutionPolicy(mode: defaultStartPolicy)
        guard
            workdayRules != original.workdayRules
                || routineCadence != original.routineCadence
                || scheduleRules != original.scheduleRules
                || interruptionProtection
                    != original.interruptionProtection
                || protectedApplications != original.protectedApplications
                || breakExperience != original.breakExperience
                || appearance != original.appearance
                || iconPalette != original.iconPalette
                || executionPolicy != original.executionPolicy
        else {
            return original
        }
        let (revision, overflow) =
            original.revision.addingReportingOverflow(1)
        guard !overflow else {
            throw GentleLoopConfigurationValidationError.invalidRevision
        }
        let configuration = GentleLoopConfiguration(
            revision: revision,
            workdayRules: workdayRules,
            routineCadence: routineCadence,
            scheduleRules: scheduleRules,
            interruptionProtection: interruptionProtection,
            breakExperience: breakExperience,
            protectedApplications: protectedApplications,
            workdayCalendar: original.workdayCalendar,
            appearance: appearance,
            iconPalette: iconPalette,
            executionPolicy: executionPolicy
        )
        try configuration.validate()
        return configuration
    }
}
