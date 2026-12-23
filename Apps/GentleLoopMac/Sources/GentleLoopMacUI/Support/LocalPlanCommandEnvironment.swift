import Foundation

import GentleLoopCore

/// Live local-only wiring for command adapters. It deliberately reuses the
/// same plan root, persisted Workday provider, and `PlanCommandService` as the
/// macOS app; it never parses or writes a selected-day plan document itself.
public struct LocalPlanCommandEnvironment: Sendable {
    public let proposalService: PlanProposalService
    /// The explicit selection or the plan-zone date when the environment opened.
    /// The proposal service evaluates the live date window separately.
    public let selectedDate: SelectedDayPlanDate
    private let repository: CoreDataM3DataRepository
    private let admission: StorageRootAdmission?

    /// Includes command failure and output failure; do not rely on process exit
    /// or repository deallocation to advertise attachment drain.
    public func close() throws {
        try repository.shutdown()
        try admission?.close()
    }

    public static func live() throws -> Self {
        try Self(
            dataStoreURL: LiveDataStoreRoot.defaultURL()
        )
    }

    public init(
        dataStoreURL: URL,
        selectedDate: SelectedDayPlanDate? = nil,
        now: @escaping () -> Date = Date.init,
        timeZone: TimeZone = .autoupdatingCurrent
    ) throws {
        let admission = try StorageRootAdmission.join(at: dataStoreURL, role: .command)
        self.admission = admission
        var openingRepository: CoreDataM3DataRepository?
        var published = false
        defer {
            if !published { try? openingRepository?.shutdown(); try? admission?.close() }
        }
        guard !ResetRecoveryCoordinator.isPending(in: dataStoreURL) else {
            throw LocalPlanCommandEnvironmentError.resetInProgress
        }
        let repository = try M3DataBootstrap.open(
            dataRootURL: dataStoreURL,
            now: now(),
            fallbackTimeZone: timeZone,
            makeID: UUID.init, admission: admission
        ).repository
        openingRepository = repository
        self.repository = repository
        let configurationStore = M3GentleLoopConfigurationStore(
            repository: repository, observationClock: now, timeZone: timeZone
        )
        guard try configurationStore.load() != nil else {
            throw LocalPlanCommandEnvironmentError.missingConfiguration
        }
        let zones = try FutureWorkdayService(repository: repository, clock: now, timeZone: timeZone).planTimeZones()
        // Mixed historical anchors remain inspectable; every write is refused.
        let zone = zones.writeTimeZone ?? zones.displayTimeZone
        self.selectedDate = selectedDate ?? Self.currentLocalDate(now: now(), timeZone: zone)
        // A calendar the planner app executes takes proposal and apply writes
        // through its planning gate. Blocks that have started stay read-only
        // (the `.unstarted` policy); the app applies other edits to today's run.
        let scope = try M3ExecutorLaunchScope.executing(dataRoot: dataStoreURL)
        let planStore = M3SelectedDayPlanStore(
            repository: repository,
            timeZone: zone, observationClock: now, fallbackTimeZone: timeZone
        )
        let planService = PlanCommandService(
            store: planStore,
            workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(
                configurationStore: configurationStore
            ),
            editPolicy: zones.writeTimeZone == nil
                ? .readOnly(now: now, timeZoneIdentifier: zone.identifier)
                : .unstarted(now: now, timeZoneIdentifier: zone.identifier)
        )
        var writeGate: PlanProposalService.WriteGate?
        var readGate: PlanProposalService.WriteGate?
        if let scope {
            writeGate = { @Sendable operation in try scope.withPlanningGate(operation) }
            readGate = { @Sendable operation in try scope.withPlanningGate(operation) }
        }
        proposalService = PlanProposalService(
            planService: planService,
            proposalStore: M3PlanProposalStore(repository: repository),
            writeGate: writeGate,
            readGate: readGate
        ) { date in
            if let selectedDate { return date == selectedDate }
            guard let today = planService.currentLocalDate() else { return false }
            return WorkdayCalendar.containsRemainingWeekDate(date, today: today)
        }
        published = true
    }

    public static func currentLocalDate(
        now: Date = Date(),
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> SelectedDayPlanDate {
        // Plan document keys are Gregorian floating-local dates regardless of
        // the user's preferred presentation calendar.
        WorkdayCalendar.date(at: now, in: timeZone)
    }
}

public enum LocalPlanCommandEnvironmentError: Error, Equatable, Sendable {
    case missingConfiguration
    case resetInProgress
}
