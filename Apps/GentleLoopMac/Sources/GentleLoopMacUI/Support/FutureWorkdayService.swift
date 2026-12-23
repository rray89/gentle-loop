import Foundation
import GentleLoopCore

public enum FutureWorkdayError: Error, Equatable {
    case readOnlyDate, staleSnapshot, invalidTime, conflicts([UUID]), unavailable
    /// Today's Workday has begun (or the new start has already passed), so
    /// its start and tracking stay as they are.
    case startFixed
    /// Today's Workday may not end at or before the current time.
    case endInPast
}

/// Display and write authority are separate. A store whose historical plans
/// carry different anchors stays readable, but nothing may author in it.
public struct PlanTimeZoneResolution: Equatable, Sendable {
    /// Selects the current civil date and presents persisted plans.
    public let displayTimeZone: TimeZone
    /// The one anchor that may author plans or Workdays. It is nil while
    /// persisted occurrences disagree and no Workday calendar settles them.
    public let writeTimeZone: TimeZone?

    /// The same resolution, however its time zones are spelled or created.
    func resolvesLike(_ other: PlanTimeZoneResolution) -> Bool {
        displayTimeZone.identifier == other.displayTimeZone.identifier
            && writeTimeZone?.identifier == other.writeTimeZone?.identifier
    }
}

public struct FutureWorkdayEditSnapshot: Equatable, Sendable {
    public let date: SelectedDayPlanDate
    public let configurationRevision: Int
    public let plan: SelectedDayPlan
    public let workday: SelectedDayPlanWorkday
    public let timeZone: TimeZone
}

/// The injected clock follows the app/Lab clock's existing serialized access
/// contract. Every mutation invokes it inside the repository authority lock.
public struct FutureWorkdayService: @unchecked Sendable {
    let repository: CoreDataM3DataRepository
    let clock: () -> Date
    let fallbackTimeZone: TimeZone

    public init(repository: CoreDataM3DataRepository, clock: @escaping () -> Date = Date.init,
                timeZone: TimeZone = .current) {
        self.repository = repository; self.clock = clock; fallbackTimeZone = timeZone
    }

    /// The write anchor. It throws `unavailable` when historical anchors are
    /// ambiguous; read-only callers use `planTimeZones()` instead.
    public func anchorTimeZone() throws -> TimeZone {
        guard let zone = try planTimeZones().writeTimeZone else { throw FutureWorkdayError.unavailable }
        return zone
    }

    public func planTimeZones() throws -> PlanTimeZoneResolution {
        let state = try repository.loadSnapshot()
        guard let runtime = state.runtime else { throw FutureWorkdayError.unavailable }
        let configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
        return try WorkdayMutationPolicy.planTimeZones(configuration: configuration, runtime: runtime,
                                                       occurrences: state.plannedOccurrences, fallback: fallbackTimeZone)
    }

    /// The anchor zones stored occurrences carry, normalized, from one narrow
    /// read. Only a change in them, or in the Workday calendar or session
    /// that `planTimeZones` also reads, can move plan authority.
    public func storedAnchorIdentifiers() throws -> Set<String> {
        Set(try repository.loadPlannedAnchorIdentifiers().map(WorkdayMutationPolicy.normalizedIdentifier))
    }

    /// The zone each persisted block was authored in, for dates `first...last`,
    /// keyed by date then block, from one ranged read. Presentation only:
    /// plans keep their authored civil minutes and are never re-timed here.
    public func authoredTimeZones(
        from first: SelectedDayPlanDate, through last: SelectedDayPlanDate
    ) throws -> [SelectedDayPlanDate: [UUID: String]] {
        var result: [SelectedDayPlanDate: [UUID: String]] = [:]
        for occurrence in try repository.loadPlannedOccurrences(fromDateKey: first.storageKey, throughDateKey: last.storageKey) {
            guard let date = SelectedDayPlanDate(iso8601Date: occurrence.dateKey) else { continue }
            result[date, default: [:]][occurrence.occurrenceID] =
                WorkdayMutationPolicy.normalizedIdentifier(occurrence.anchorTimeZoneIdentifier)
        }
        return result
    }

    public func load(for date: SelectedDayPlanDate) throws -> FutureWorkdayEditSnapshot {
        let state = try repository.loadSnapshot()
        guard let runtime = state.runtime else { throw FutureWorkdayError.unavailable }
        let configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
        try configuration.validate()
        // A read writes nothing. Without write authority a date presents in the
        // zone its own occurrences were authored in, else the display zone;
        // `save` re-resolves authority under the lock and refuses.
        let zones = try WorkdayMutationPolicy.planTimeZones(configuration: configuration, runtime: runtime,
                                                            occurrences: state.plannedOccurrences, fallback: fallbackTimeZone)
        let zone = zones.writeTimeZone
            ?? WorkdayMutationPolicy.persistedTimeZone(for: date, in: state.plannedOccurrences)
            ?? zones.displayTimeZone
        let workday = try configuration.workday(for: date)
        let plan = try state.planDocuments.first(where: { $0.dateKey == date.storageKey }).map {
            try JSONDecoder().decode(SelectedDayPlan.self, from: $0.payload)
        } ?? .empty(for: date)
        return .init(date: date, configurationRevision: configuration.revision, plan: plan, workday: workday, timeZone: zone)
    }

    /// Returns the configuration this transaction committed, so callers adopt
    /// it without a separate read-back that could fail after the commit.
    @discardableResult
    public func save(_ workday: SelectedDayPlanWorkday, replacing snapshot: FutureWorkdayEditSnapshot) throws
        -> GentleLoopConfiguration {
        try repository.commitWorkdayConfiguration { runtime, documents, occurrences, _ in
            let decoder = JSONDecoder()
            let current = try decoder.decode(GentleLoopConfiguration.self, from: runtime.configuration)
            try current.validate()
            let zone = try WorkdayMutationPolicy.anchorTimeZone(configuration: current, runtime: runtime, occurrences: occurrences, fallback: fallbackTimeZone)
            let now = try WorkdayMutationPolicy.trustedNow(clock(), session: runtime.session)
            let today = WorkdayCalendar.date(at: now, in: zone).storageKey
            // Past dates are fixed. Today stays editable while the planner
            // runs it: its start is fixed once it begins, and its end may move
            // earlier or later but not to or before now.
            guard snapshot.date.storageKey >= today else { throw FutureWorkdayError.readOnlyDate }
            let plan = try documents.first(where: { $0.dateKey == snapshot.date.storageKey }).map {
                try decoder.decode(SelectedDayPlan.self, from: $0.payload)
            } ?? .empty(for: snapshot.date)
            guard current.revision == snapshot.configurationRevision, plan == snapshot.plan,
                  zone == snapshot.timeZone, try current.workday(for: snapshot.date) == snapshot.workday else {
                throw FutureWorkdayError.staleSnapshot
            }
            guard workday.isValid, workday.startMinute < 1_440,
                  let start = try? SelectedDayPlanTime.instant(on: snapshot.date, minute: workday.startMinute, in: zone),
                  let end = try? SelectedDayPlanTime.instant(on: snapshot.date, minute: workday.endMinute, in: zone), start < end else {
                throw FutureWorkdayError.invalidTime
            }
            if snapshot.date.storageKey == today {
                try WorkdayMutationPolicy.requireTodayEdit(workday, replacing: snapshot.workday, on: snapshot.date,
                                                           start: start, end: end, now: now, zone: zone)
            }
            let conflicts = plan.blocks.filter { !workday.contains(startMinute: $0.startMinute, endMinute: $0.endMinute) }
            guard conflicts.isEmpty else { throw FutureWorkdayError.conflicts(conflicts.map(\.id)) }
            guard workday != snapshot.workday else { return (runtime.configuration, current) }
            var calendar = try WorkdayMutationPolicy.initialCalendar(configuration: current, runtime: runtime, zone: zone)
            let revision = (calendar.dateSnapshots.first { $0.date == snapshot.date }?.revision ?? 0) + 1
            calendar.dateSnapshots.removeAll { $0.date == snapshot.date }
            calendar.dateSnapshots.append(.init(date: snapshot.date, revision: revision,
                                                 ruleID: try current.workdayRule(for: snapshot.date).id,
                                                 workday: workday, startsAt: start, endsAt: end))
            calendar.dateSnapshots.sort { $0.date.storageKey < $1.date.storageKey }
            let committed = current.withNextRevision(workdayCalendar: calendar)
            try committed.validate()
            return (try JSONEncoder().encode(committed), committed)
        }
    }
}

enum WorkdayMutationPolicy {
    /// Today's edit rules. Once today's tracked Workday has begun its start
    /// and tracking are fixed; a start that changes (or tracking turned on)
    /// must not already have passed; an enabled end must be later than now.
    static func requireTodayEdit(_ workday: SelectedDayPlanWorkday, replacing saved: SelectedDayPlanWorkday,
                                 on date: SelectedDayPlanDate, start: Date, end: Date, now: Date,
                                 zone: TimeZone) throws {
        let savedStart = try? SelectedDayPlanTime.instant(on: date, minute: saved.startMinute, in: zone)
        let begun = saved.isEnabled && (savedStart.map { now >= $0 } ?? true)
        if begun, !workday.isEnabled || workday.startMinute != saved.startMinute {
            throw FutureWorkdayError.startFixed
        }
        guard workday.isEnabled else { return }
        if (!saved.isEnabled || workday.startMinute != saved.startMinute), start < now {
            throw FutureWorkdayError.startFixed
        }
        guard end > now else { throw FutureWorkdayError.endInPast }
    }

    /// An already materialized current window is stronger evidence than the
    /// latest legacy weekly rule. Freeze it when authority is first established.
    static func initialCalendar(configuration: GentleLoopConfiguration, runtime: M3RuntimeState,
                                zone: TimeZone) throws -> WorkdayCalendar {
        if let calendar = configuration.workdayCalendar { return calendar }
        var result = WorkdayCalendar(anchorTimeZoneIdentifier: zone.identifier, baselineRules: configuration.workdayRules)
        guard let data = runtime.session else { return result }
        let state = try JSONDecoder().decode(SessionSnapshot.self, from: data).state
        guard let id = state.currentWorkdayInstanceID,
              let instance = state.workdayInstances.first(where: { $0.id == id }),
              let date = SelectedDayPlanDate(iso8601Date: instance.localDayKey) else { return result }
        guard TimeZone(identifier: instance.timeZoneIdentifier) == zone else { throw FutureWorkdayError.unavailable }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        let startValues = calendar.dateComponents([.hour, .minute, .second], from: instance.startAt)
        let endValues = calendar.dateComponents([.hour, .minute, .second], from: instance.endAt)
        let dayEnd = try SelectedDayPlanTime.instant(on: date, minute: 1_440, in: zone)
        let start = startValues.hour! * 60 + startValues.minute!
        let end = instance.endAt == dayEnd ? 1_440 : endValues.hour! * 60 + endValues.minute!
        guard startValues.second == 0, endValues.second == 0,
              instance.startAt == (try? SelectedDayPlanTime.instant(on: date, minute: start, in: zone)),
              instance.endAt == (try? SelectedDayPlanTime.instant(on: date, minute: end, in: zone)), end > start else {
            throw FutureWorkdayError.unavailable
        }
        result.dateSnapshots = [.init(date: date, revision: instance.ruleRevision, ruleID: instance.ruleID,
                                      workday: .init(isEnabled: true, startMinute: start, endMinute: end),
                                      startsAt: instance.startAt, endsAt: instance.endAt)]
        return result
    }

    static func anchorTimeZone(configuration: GentleLoopConfiguration, runtime: M3RuntimeState,
                               occurrences: [M3PlannedOccurrence], fallback: TimeZone) throws -> TimeZone {
        guard let zone = try planTimeZones(configuration: configuration, runtime: runtime,
                                           occurrences: occurrences, fallback: fallback).writeTimeZone else {
            throw FutureWorkdayError.unavailable
        }
        return zone
    }

    static func planTimeZones(configuration: GentleLoopConfiguration, runtime: M3RuntimeState,
                              occurrences: [M3PlannedOccurrence], fallback: TimeZone) throws -> PlanTimeZoneResolution {
        if let identifier = configuration.workdayCalendar?.anchorTimeZoneIdentifier {
            guard let zone = TimeZone(identifier: identifier) else { throw FutureWorkdayError.unavailable }
            return .init(displayTimeZone: zone, writeTimeZone: zone)
        }
        let identifiers = anchorIdentifiers(occurrences)
        if identifiers.count == 1, let identifier = identifiers.first, let zone = TimeZone(identifier: identifier) {
            return .init(displayTimeZone: zone, writeTimeZone: zone)
        }
        var ambient = fallback
        if let identifier = try sessionTimeZoneIdentifier(runtime) {
            guard let zone = TimeZone(identifier: identifier) else { throw FutureWorkdayError.unavailable }
            ambient = zone
        }
        // Choosing one of several historical anchors would re-time the others,
        // so the ambient zone may present them but never authorize a write.
        return .init(displayTimeZone: ambient, writeTimeZone: identifiers.count > 1 ? nil : ambient)
    }

    /// The zone the persisted session runs in. With no Workday calendar and no
    /// stored occurrence, plans present and author in it.
    static func sessionTimeZoneIdentifier(_ runtime: M3RuntimeState?) throws -> String? {
        guard let session = runtime?.session else { return nil }
        struct Anchor: Decodable { let timeZoneIdentifier: String }
        return try JSONDecoder().decode(Anchor.self, from: session).timeZoneIdentifier
    }

    /// Equivalent spellings of one zone (for example UTC and GMT) are one anchor.
    static func normalizedIdentifier(_ identifier: String) -> String {
        TimeZone(identifier: identifier)?.identifier ?? identifier
    }

    static func anchorIdentifiers(_ occurrences: [M3PlannedOccurrence]) -> Set<String> {
        Set(occurrences.map { normalizedIdentifier($0.anchorTimeZoneIdentifier) })
    }

    /// The zone one date was authored in, when its persisted occurrences agree.
    /// Reads use it to present that date without write authority.
    static func persistedTimeZone(for date: SelectedDayPlanDate, in occurrences: [M3PlannedOccurrence]) -> TimeZone? {
        let identifiers = anchorIdentifiers(occurrences.filter { $0.dateKey == date.storageKey })
        guard identifiers.count == 1, let identifier = identifiers.first else { return nil }
        return TimeZone(identifier: identifier)
    }

    /// Runs inside the plan write transaction against committed state, so
    /// retries and concurrent writers cannot slip past it. The writer's zone
    /// counts even when it writes no occurrence (clearing every block).
    /// A Workday calendar names the one anchor every writer must use.
    /// Without one, a write may only keep the store's one existing anchor:
    /// mixed history has no authority, and a second zone would split it.
    /// Once no occurrence remains on any date, the anchor is the zone
    /// `planTimeZones` now resolves for this writer: the persisted session's
    /// zone, else the writer's own `fallback`. A writer that took its zone
    /// from occurrences since removed cannot commit at that zone's instants,
    /// while a client opened on a store with nothing to anchor it still
    /// writes in the zone it resolved. Without a `fallback`, the writer's own
    /// zone stands in for it.
    static func requirePlanWriteAuthority(runtime: M3RuntimeState?, existing: [M3PlannedOccurrence],
                                          writing: [M3PlannedOccurrence], writer: TimeZone,
                                          fallback: TimeZone? = nil) throws {
        let written = anchorIdentifiers(writing).union([normalizedIdentifier(writer.identifier)])
        if let runtime {
            struct CalendarAnchor: Decodable { let anchorTimeZoneIdentifier: String }
            struct Authority: Decodable { let workdayCalendar: CalendarAnchor? }
            if let calendar = try JSONDecoder().decode(Authority.self, from: runtime.configuration).workdayCalendar {
                guard written == [normalizedIdentifier(calendar.anchorTimeZoneIdentifier)] else {
                    throw SelectedDayPlanAuthorityError.anchorMismatch
                }
                return
            }
        }
        var anchors = anchorIdentifiers(existing)
        guard anchors.count <= 1 else { throw SelectedDayPlanAuthorityError.ambiguousTimeZone }
        if anchors.isEmpty, let ambient = try sessionTimeZoneIdentifier(runtime) ?? fallback?.identifier {
            anchors = [normalizedIdentifier(ambient)]
        }
        guard anchors.union(written).count == 1 else { throw SelectedDayPlanAuthorityError.anchorMismatch }
    }

    static func trustedNow(_ now: Date, session: Data?) throws -> Date {
        guard let session else { return now }
        struct Watermark: Decodable { let greatestTrustedWallTime: Date }
        return max(now, try JSONDecoder().decode(Watermark.self, from: session).greatestTrustedWallTime)
    }

    static func permitsInitialEstablishment(current: GentleLoopConfiguration, runtime: M3RuntimeState,
                                           documents: [M3PlanDocument], hasActual: Bool) -> Bool {
        guard current.workdayCalendar == nil, current.workdayRules.allSatisfy({ !$0.enabled }),
              documents.isEmpty, !hasActual, runtime.activeExecutionID == nil,
              let onboarding = runtime.onboarding,
              let progress = try? JSONDecoder().decode(OnboardingProgress.self, from: onboarding), !progress.isCompleted else { return false }
        guard let data = runtime.session else { return true }
        guard let session = try? JSONDecoder().decode(SessionSnapshot.self, from: data) else { return false }
        return session.state.activeIntent == nil && session.state.historyDeletionAt == nil && session.state.workdayInstances.isEmpty && session.state.completedIntents.isEmpty && session.state.completedScheduleOccurrences.isEmpty && session.state.completedRoutineOccurrences.isEmpty
    }

    /// Native configuration saves retain the strict persisted-plan policy and
    /// exact UTC facts, using the documents/rows from the same writer transaction.
    static func validateNativePlans(_ documents: [M3PlanDocument], occurrences: [M3PlannedOccurrence],
                                    within configuration: GentleLoopConfiguration) throws {
        let dateKeys = Set(documents.map(\.dateKey))
        guard dateKeys.count == documents.count,
              Set(occurrences.map(\.dateKey)).isSubset(of: dateKeys) else {
            throw M3DataRepositoryError.inconsistentPlanProjection
        }
        let version = M3SelectedDayResolutionDatabase.system.sample()
        var conflicts: [WorkdayPlanConflict] = []
        for document in documents {
            let plan = try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
            guard plan.date.storageKey == document.dateKey else {
                throw M3DataRepositoryError.inconsistentPlanProjection
            }
            let workday = try configuration.workday(for: plan.date)
            let excluded = plan.blocks.filter { !workday.contains(startMinute: $0.startMinute, endMinute: $0.endMinute) }
            if !excluded.isEmpty { conflicts.append(.init(date: plan.date, blocks: excluded)) }
            else {
                try plan.validateStructure(within: workday)
                if let evidence = plan.resolutionEvidence {
                    guard evidence.anchorTimeZoneIdentifier == configuration.workdayCalendar?.anchorTimeZoneIdentifier else {
                        throw M3DataRepositoryError.inconsistentPlanProjection
                    }
                }
                try M3SelectedDayPlanResolver.validateProjection(plan,
                    occurrences: occurrences.filter { $0.dateKey == document.dateKey }, databaseVersion: version)
            }
        }
        guard conflicts.isEmpty else {
            throw GentleLoopConfigurationStoreError.workdayConflicts(conflicts.sorted { $0.date.storageKey < $1.date.storageKey })
        }
        guard M3SelectedDayResolutionDatabase.system.sample() == version else {
            throw M3SelectedDayResolutionError.staleContext
        }
    }

    static func validatePlans(_ documents: [M3PlanDocument], within configuration: GentleLoopConfiguration) throws {
        var conflicts: [WorkdayPlanConflict] = []
        for document in documents {
            let plan = try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
            let workday = try configuration.workday(for: plan.date)
            let excluded = plan.blocks.filter { !workday.contains(startMinute: $0.startMinute, endMinute: $0.endMinute) }
            if !excluded.isEmpty { conflicts.append(.init(date: plan.date, blocks: excluded)) }
            else { try plan.validate(within: workday) }
        }
        guard conflicts.isEmpty else {
            throw GentleLoopConfigurationStoreError.workdayConflicts(conflicts.sorted { $0.date.storageKey < $1.date.storageKey })
        }
    }
}

extension GentleLoopConfiguration {
    func withNextRevision(workdayCalendar: WorkdayCalendar) -> Self {
        Self(revision: revision + 1, workdayRules: workdayRules, routineCadence: routineCadence,
             scheduleRules: scheduleRules, interruptionProtection: interruptionProtection,
             breakExperience: breakExperience, protectedApplications: protectedApplications,
             workdayCalendar: workdayCalendar, appearance: appearance,
             iconPalette: iconPalette, executionPolicy: executionPolicy)
    }
}
