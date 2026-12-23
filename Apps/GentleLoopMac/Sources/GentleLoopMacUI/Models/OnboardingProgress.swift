import Foundation

import GentleLoopCore

public enum OnboardingStep:
    String,
    CaseIterable,
    Codable,
    Equatable,
    Sendable
{
    case value
    case workday
    case cadence
    case style
    case presentation
    case launchAtLogin
    case ready

    /// Setup had an access step between launch at login and ready. A draft
    /// an earlier build left there continues at the last step.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        if value == "access" {
            self = .ready
            return
        }
        guard let step = OnboardingStep(rawValue: value) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unknown setup step \(value)"
            )
        }
        self = step
    }

    public var previous: OnboardingStep? {
        guard
            let index = Self.allCases.firstIndex(of: self),
            index > Self.allCases.startIndex
        else {
            return nil
        }
        return Self.allCases[Self.allCases.index(before: index)]
    }

    public var next: OnboardingStep? {
        guard
            let index = Self.allCases.firstIndex(of: self),
            index < Self.allCases.index(before: Self.allCases.endIndex)
        else {
            return nil
        }
        return Self.allCases[Self.allCases.index(after: index)]
    }
}

public struct OnboardingWorkday:
    Codable,
    Equatable,
    Identifiable,
    Sendable
{
    public var id: Weekday {
        weekday
    }

    public let weekday: Weekday
    public var enabled: Bool
    public var startMinute: Int
    public var endMinute: Int

    public init(
        weekday: Weekday,
        enabled: Bool,
        startMinute: Int,
        endMinute: Int
    ) {
        self.weekday = weekday
        self.enabled = enabled
        self.startMinute = startMinute
        self.endMinute = endMinute
    }
}

/// When the first automatic focus begins if Finish Setup completes setup
/// now, so the Ready step promises only what Finish Setup will do.
public enum OnboardingFirstFocus: Equatable, Sendable {
    /// Now is inside the chosen workday, so Finish Setup begins it.
    case atFinish
    /// Now is outside it, or automation is held until a later workday, so
    /// that workday's start begins it.
    case atWorkdayStart(Date, timeZoneIdentifier: String)
}

extension OnboardingFirstFocus {
    /// The Ready step's line for this first focus.
    func readyLine(
        focusMinutes: Int,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        switch self {
        case .atFinish:
            return GentleLoopLocalization.format(
                "onboarding.ready.first_transition",
                locale: locale,
                arguments: [focusMinutes]
            )
        case let .atWorkdayStart(start, timeZoneIdentifier):
            // The date as well as the weekday: a start more than a week
            // away (a date override) must not read as the coming one.
            var style = Date.FormatStyle.dateTime
                .weekday(.wide)
                .month(.wide)
                .day()
                .hour()
                .minute()
                .locale(locale)
            style.timeZone = TimeZone(identifier: timeZoneIdentifier)
                ?? .autoupdatingCurrent
            return GentleLoopLocalization.format(
                "onboarding.ready.first_transition_at_workday_start",
                locale: locale,
                arguments: [start.formatted(style)]
            )
        }
    }
}

public enum OnboardingProgressValidationError:
    Error,
    Equatable,
    Sendable
{
    case unsupportedSchema(Int)
    case invalidWorkdays
    case invalidCadence
}

public struct OnboardingProgress:
    Codable,
    Equatable,
    Sendable
{
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public var currentStep: OnboardingStep
    public var workdays: [OnboardingWorkday]
    public var cadence: RoutineCadence
    public var breakExperience: BreakExperienceConfiguration
    public var launchAtLoginEnabled: Bool
    public private(set) var isCompleted: Bool
    private var resumeAutomationOnCompletion: Bool?

    /// Only unfinished setup can still resume automation. A request that
    /// an older build left in finished setup no longer applies, so setup
    /// reopened from the Window menu keeps a pause the user chose since.
    var shouldResumeAutomationOnCompletion: Bool {
        !isCompleted && resumeAutomationOnCompletion == true
    }

    public init(
        currentStep: OnboardingStep,
        workdays: [OnboardingWorkday],
        cadence: RoutineCadence,
        breakExperience: BreakExperienceConfiguration,
        launchAtLoginEnabled: Bool,
        isCompleted: Bool
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.currentStep = currentStep
        self.workdays = workdays
        self.cadence = cadence
        self.breakExperience = breakExperience
        self.launchAtLoginEnabled = launchAtLoginEnabled
        self.isCompleted = isCompleted
        resumeAutomationOnCompletion = nil
    }

    public static func fresh(
        configuration: GentleLoopConfiguration,
        launchAtLoginEnabled: Bool
    ) -> OnboardingProgress {
        let preservesConfiguredWorkweek =
            configuration.workdayRules.contains(where: \.enabled)
        let workdays = Weekday.allCases.compactMap { weekday in
            configuration.workdayRules.first {
                $0.weekday == weekday
            }.map { rule in
                OnboardingWorkday(
                    weekday: weekday,
                    enabled: preservesConfiguredWorkweek
                        ? rule.enabled
                        : Self.recommendedWeekdays.contains(weekday),
                    startMinute: rule.localStartTime.hour * 60
                        + rule.localStartTime.minute,
                    endMinute: preservesConfiguredWorkweek
                        ? rule.localEndTime.hour * 60
                            + rule.localEndTime.minute
                        : 20 * 60
                )
            }
        }
        return OnboardingProgress(
            currentStep: .value,
            workdays: workdays,
            cadence: configuration.routineCadence,
            breakExperience: configuration.breakExperience,
            launchAtLoginEnabled: launchAtLoginEnabled,
            isCompleted: false
        )
    }

    /// Reset returns to setup as a fresh install does. Its session waits
    /// paused until then, so Finish Setup resumes automation just as it
    /// does after a first launch; only a pause the user chose survives
    /// setup.
    static func afterReset(
        configuration: GentleLoopConfiguration
    ) -> OnboardingProgress {
        var progress = fresh(
            configuration: configuration,
            launchAtLoginEnabled: false
        )
        progress.requestAutomationResumeOnCompletion()
        return progress
    }

    public static func completed(
        configuration: GentleLoopConfiguration,
        launchAtLoginEnabled: Bool
    ) -> OnboardingProgress {
        var progress = fresh(
            configuration: configuration,
            launchAtLoginEnabled: launchAtLoginEnabled
        )
        progress.currentStep = .ready
        progress.isCompleted = true
        return progress
    }

    public mutating func moveForward() {
        guard let next = currentStep.next else {
            return
        }
        currentStep = next
    }

    public mutating func moveBack() {
        guard let previous = currentStep.previous else {
            return
        }
        currentStep = previous
    }

    /// Finishing setup consumes its resume request.
    mutating func markCompleted() {
        currentStep = .ready
        isCompleted = true
        resumeAutomationOnCompletion = nil
    }

    mutating func requestAutomationResumeOnCompletion() {
        resumeAutomationOnCompletion = true
    }

    mutating func preserveAutomationResumeRequest(
        from progress: OnboardingProgress
    ) {
        if progress.shouldResumeAutomationOnCompletion {
            requestAutomationResumeOnCompletion()
        }
    }

    public func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw OnboardingProgressValidationError.unsupportedSchema(
                schemaVersion
            )
        }
        guard
            workdays.count == Weekday.allCases.count,
            Set(workdays.map(\.weekday)) == Set(Weekday.allCases),
            workdays.allSatisfy({
                (0..<(24 * 60)).contains($0.startMinute)
                    && (0..<(24 * 60)).contains($0.endMinute)
                    && $0.startMinute != $0.endMinute
            })
        else {
            throw OnboardingProgressValidationError.invalidWorkdays
        }
        guard
            cadence.isValid,
            (TimeInterval(5 * 60)...TimeInterval(180 * 60))
                .contains(cadence.focusDuration),
            (TimeInterval(5 * 60)...TimeInterval(60 * 60))
                .contains(cadence.shortRestDuration),
            (TimeInterval(10 * 60)...TimeInterval(120 * 60))
                .contains(cadence.longRestDuration),
            (1...8).contains(cadence.longRestAfterFocusCount),
            (TimeInterval(0)...TimeInterval(120))
                .contains(cadence.headsUpDuration),
            cadence.focusDuration
                .truncatingRemainder(dividingBy: 60) == 0,
            cadence.shortRestDuration
                .truncatingRemainder(dividingBy: 60) == 0,
            cadence.longRestDuration
                .truncatingRemainder(dividingBy: 60) == 0,
            cadence.headsUpDuration
                .truncatingRemainder(dividingBy: 1) == 0,
            !isCompleted || currentStep == .ready
        else {
            throw OnboardingProgressValidationError.invalidCadence
        }
    }

    private static let recommendedWeekdays: Set<Weekday> = [
        .monday,
        .tuesday,
        .wednesday,
        .thursday,
        .friday,
    ]
}
