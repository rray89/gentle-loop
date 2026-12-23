import Foundation

import GentleLoopCore

public enum GentleLoopConfigurationValidationError:
    Error,
    Equatable,
    Sendable
{
    case invalidCadence
    case invalidRevision
    case invalidWorkdayShape
    case invalidProtectionConfiguration
}

public struct GentleLoopConfiguration:
    Codable,
    Equatable,
    Sendable
{
    public static let currentSchemaVersion = 3

    public let schemaVersion: Int
    public let revision: Int
    public var workdayRules: [WorkdayRule]
    public internal(set) var workdayCalendar: WorkdayCalendar?
    public var routineCadence: RoutineCadence
    public var scheduleRules: [ScheduleRule]
    public var interruptionProtection:
        InterruptionProtectionConfiguration
    public var breakExperience: BreakExperienceConfiguration
    public var appearance: GentleLoopAppearance
    public var iconPalette: GentleLoopRetiredIconPalette
    public var protectedApplications: [ProtectedApplicationSelection]
    public var executionPolicy: GentleLoopExecutionPolicy?

    public init(
        revision: Int = 0,
        workdayRules: [WorkdayRule],
        routineCadence: RoutineCadence,
        scheduleRules: [ScheduleRule],
        interruptionProtection:
            InterruptionProtectionConfiguration = .recommended,
        breakExperience:
            BreakExperienceConfiguration = .recommended,
        protectedApplications: [ProtectedApplicationSelection] = [],
        workdayCalendar: WorkdayCalendar? = nil,
        appearance: GentleLoopAppearance = .system,
        iconPalette: GentleLoopRetiredIconPalette = .warm,
        executionPolicy: GentleLoopExecutionPolicy? = nil
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.revision = revision
        self.workdayRules = workdayRules
        self.workdayCalendar = workdayCalendar
        self.routineCadence = routineCadence
        self.scheduleRules = scheduleRules
        self.interruptionProtection = interruptionProtection
        self.breakExperience = breakExperience
        self.appearance = appearance
        self.iconPalette = iconPalette
        self.protectedApplications = protectedApplications
        self.executionPolicy = executionPolicy
    }

    public static func fresh(
        makeID: () throws -> UUID
    ) rethrows -> GentleLoopConfiguration {
        GentleLoopConfiguration(
            workdayRules: try Weekday.allCases.map { weekday in
                WorkdayRule(
                    id: try makeID(),
                    revision: 0,
                    weekday: weekday,
                    enabled: false,
                    localStartTime: LocalTime(hour: 9, minute: 0),
                    localEndTime: LocalTime(hour: 17, minute: 0)
                )
            },
            routineCadence: .recommended,
            scheduleRules: [],
            interruptionProtection: .recommended,
            breakExperience: .recommended
        )
    }

    public func validate() throws {
        try workdayCalendar?.validate()
        guard interruptionProtection.isValid,
              protectedApplications.allSatisfy(\.isValid),
              Set(protectedApplications.map(\.id)).count == protectedApplications.count
        else {
            throw GentleLoopConfigurationValidationError
                .invalidProtectionConfiguration
        }
        guard
            routineCadence.isValid,
            (TimeInterval(5 * 60)...TimeInterval(180 * 60)).contains(
                routineCadence.focusDuration
            ),
            (TimeInterval(5 * 60)...TimeInterval(60 * 60)).contains(
                routineCadence.shortRestDuration
            ),
            (TimeInterval(10 * 60)...TimeInterval(120 * 60)).contains(
                routineCadence.longRestDuration
            ),
            (1...8).contains(
                routineCadence.longRestAfterFocusCount
            ),
            (TimeInterval(0)...TimeInterval(120)).contains(
                routineCadence.headsUpDuration
            ),
            routineCadence.focusDuration
                .truncatingRemainder(dividingBy: 60) == 0,
            routineCadence.shortRestDuration
                .truncatingRemainder(dividingBy: 60) == 0,
            routineCadence.longRestDuration
                .truncatingRemainder(dividingBy: 60) == 0,
            routineCadence.headsUpDuration
                .truncatingRemainder(dividingBy: 1) == 0
        else {
            throw GentleLoopConfigurationValidationError.invalidCadence
        }
        guard
            (0..<Int.max).contains(revision),
            workdayRules.allSatisfy({
                (0..<Int.max).contains($0.revision)
            }),
            scheduleRules.allSatisfy({
                (0..<Int.max).contains($0.revision)
            })
        else {
            throw GentleLoopConfigurationValidationError.invalidRevision
        }
        guard
            workdayRules.count == Weekday.allCases.count,
            Set(workdayRules.map(\.weekday))
                == Set(Weekday.allCases)
        else {
            throw GentleLoopConfigurationValidationError
                .invalidWorkdayShape
        }
        if let invalidWorkday = workdayRules.first(where: {
            !$0.localStartTime.isValid || !$0.localEndTime.isValid
        }) {
            throw WorkdayScheduleValidationError.invalidRule(
                invalidWorkday.id
            )
        }
        if let invalidSchedule = scheduleRules.first(where: {
            $0.duration
                    .truncatingRemainder(dividingBy: 60) != 0
                || $0.gracePeriod
                    .truncatingRemainder(dividingBy: 60) != 0
        }) {
            throw ScheduleValidationError.invalidRule(
                invalidSchedule.id
            )
        }
        try ScheduleValidator.validate(
            scheduleRules,
            within: workdayRules
        )
    }

    public func isValidSuccessor(
        of prior: GentleLoopConfiguration
    ) -> Bool {
        guard self != prior else {
            return true
        }
        let (expectedRevision, overflow) =
            prior.revision.addingReportingOverflow(1)
        guard
            !overflow,
            revision == expectedRevision,
            schemaVersion == prior.schemaVersion
        else {
            return false
        }
        return revisionsAreMonotonic(
            current: prior.workdayRules,
            next: workdayRules,
            contentMatches: { current, next in
                current.id == next.id
                    && current.weekday == next.weekday
                    && current.enabled == next.enabled
                    && current.localStartTime == next.localStartTime
                    && current.localEndTime == next.localEndTime
            }
        ) && revisionsAreMonotonic(
            current: prior.scheduleRules,
            next: scheduleRules,
            contentMatches: { current, next in
                current.id == next.id
                    && current.kind == next.kind
                    && current.weekdays == next.weekdays
                    && current.localStartTime == next.localStartTime
                    && current.duration == next.duration
                    && current.enabled == next.enabled
                    && current.startPolicy == next.startPolicy
                    && current.gracePeriod == next.gracePeriod
                    && current.timeZoneMode == next.timeZoneMode
            }
        ) && interruptionProtection.isValid
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case revision
        case workdayRules
        case workdayCalendar
        case routineCadence
        case scheduleRules
        case interruptionProtection
        case breakExperience
        case appearance
        case iconPalette
        case protectedApplications
        case executionPolicy
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedSchema = try container.decode(
            Int.self,
            forKey: .schemaVersion
        )
        guard
            decodedSchema >= 1,
            decodedSchema <= Self.currentSchemaVersion
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: container,
                debugDescription:
                    "Unsupported Gentle Loop configuration schema"
            )
        }
        schemaVersion = Self.currentSchemaVersion
        if container.contains(.executionPolicy) {
            guard decodedSchema == 3 else {
                throw DecodingError.dataCorruptedError(forKey: .executionPolicy, in: container, debugDescription: "Execution policy requires schema 3")
            }
            executionPolicy = try container.decode(GentleLoopExecutionPolicy.self, forKey: .executionPolicy)
        } else { executionPolicy = nil }
        revision = try container.decode(Int.self, forKey: .revision)
        workdayRules = try container.decode(
            [WorkdayRule].self,
            forKey: .workdayRules
        )
        workdayCalendar = try container.decodeIfPresent(WorkdayCalendar.self, forKey: .workdayCalendar)
        routineCadence = try container.decode(
            RoutineCadence.self,
            forKey: .routineCadence
        )
        scheduleRules = try container.decode(
            [ScheduleRule].self,
            forKey: .scheduleRules
        )
        interruptionProtection = try container.decodeIfPresent(
            InterruptionProtectionConfiguration.self,
            forKey: .interruptionProtection
        ) ?? .recommended
        protectedApplications = try container.decodeIfPresent(
            [ProtectedApplicationSelection].self,
            forKey: .protectedApplications
        ) ?? []
        appearance = try container.decodeIfPresent(
            GentleLoopAppearance.self,
            forKey: .appearance
        ) ?? .system
        iconPalette = try container.decodeIfPresent(
            GentleLoopRetiredIconPalette.self,
            forKey: .iconPalette
        ) ?? .warm
        breakExperience = try container.decodeIfPresent(
            BreakExperienceConfiguration.self,
            forKey: .breakExperience
        ) ?? .recommended
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(
            Self.currentSchemaVersion,
            forKey: .schemaVersion
        )
        try container.encode(revision, forKey: .revision)
        try container.encode(workdayRules, forKey: .workdayRules)
        try container.encodeIfPresent(workdayCalendar, forKey: .workdayCalendar)
        try container.encode(routineCadence, forKey: .routineCadence)
        try container.encode(scheduleRules, forKey: .scheduleRules)
        try container.encode(
            interruptionProtection,
            forKey: .interruptionProtection
        )
        try container.encode(appearance, forKey: .appearance)
        try container.encode(iconPalette, forKey: .iconPalette)
        try container.encode(protectedApplications, forKey: .protectedApplications)
        try container.encodeIfPresent(executionPolicy, forKey: .executionPolicy)
        try container.encode(
            breakExperience,
            forKey: .breakExperience
        )
    }

    private func revisionsAreMonotonic<Rule: Identifiable>(
        current: [Rule],
        next: [Rule],
        revision: (Rule) -> Int,
        contentMatches: (Rule, Rule) -> Bool
    ) -> Bool where Rule.ID == UUID {
        let currentByID = Dictionary(
            uniqueKeysWithValues: current.map { ($0.id, $0) }
        )
        for nextRule in next {
            guard let currentRule = currentByID[nextRule.id] else {
                guard revision(nextRule) == 0 else {
                    return false
                }
                continue
            }
            let delta = contentMatches(currentRule, nextRule) ? 0 : 1
            let (expected, overflow) = revision(currentRule)
                .addingReportingOverflow(delta)
            guard
                !overflow,
                revision(nextRule) == expected
            else {
                return false
            }
        }
        return true
    }

    private func revisionsAreMonotonic(
        current: [WorkdayRule],
        next: [WorkdayRule],
        contentMatches: (WorkdayRule, WorkdayRule) -> Bool
    ) -> Bool {
        revisionsAreMonotonic(
            current: current,
            next: next,
            revision: \.revision,
            contentMatches: contentMatches
        )
    }

    private func revisionsAreMonotonic(
        current: [ScheduleRule],
        next: [ScheduleRule],
        contentMatches: (ScheduleRule, ScheduleRule) -> Bool
    ) -> Bool {
        revisionsAreMonotonic(
            current: current,
            next: next,
            revision: \.revision,
            contentMatches: contentMatches
        )
    }
}
