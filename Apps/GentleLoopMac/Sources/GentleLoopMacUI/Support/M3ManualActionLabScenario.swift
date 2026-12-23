#if DEBUG
import Foundation

import GentleLoopCore

enum M3ManualActionLabScenario {
    static let date = SelectedDayPlanDate(year: 2026, month: 9, day: 14)
    static let dateKey = date.storageKey
    static let timeZone = TimeZone(secondsFromGMT: 0)!
    static let workdayStart = TemporalLabFoundationSample.start
    static let workdayEnd = workdayStart.addingTimeInterval(42 * 60)
    static let initialTime = workdayStart

    static let focusAID = identifier(1)
    static let restAID = identifier(2)
    static let focusBID = identifier(3)
    static let restBID = identifier(4)
    static let focusCID = identifier(5)
    static let restCID = identifier(6)

    static let admission: M3RuntimeScenarioAdmissionProvider = { snapshot in
        try admit(snapshot)
    }

    static func makeSnapshot(identity: UUID) throws -> M3DataSnapshot {
        let blocks = expectedBlocks
        let plan = SelectedDayPlan(date: date, revision: 1, blocks: blocks)
        try plan.validate()

        let workdayRules = Weekday.allCases.map { weekday in
            WorkdayRule(
                id: identifier(UInt64(100 + weekday.rawValue)),
                revision: 0,
                weekday: weekday,
                enabled: true,
                localStartTime: LocalTime(hour: 9, minute: 0),
                localEndTime: LocalTime(hour: 9, minute: 42)
            )
        }
        let configuration = GentleLoopConfiguration(
            workdayRules: workdayRules,
            routineCadence: .recommended,
            scheduleRules: [],
            workdayCalendar: WorkdayCalendar(
                anchorTimeZoneIdentifier: timeZone.identifier,
                baselineRules: workdayRules
            )
        )
        try configuration.validate()

        return M3DataSnapshot(
            plannedOccurrences: blocks.map { block in
                M3PlannedOccurrence(
                    occurrenceID: block.id,
                    dateKey: dateKey,
                    planRevision: plan.revision,
                    kind: block.kind == .focus ? .focus : .rest,
                    startsAt: instant(minute: block.startMinute),
                    endsAt: instant(minute: block.endMinute),
                    anchorTimeZoneIdentifier: timeZone.identifier
                )
            },
            actualIntervals: [],
            runtime: M3RuntimeState(
                deviceID: identity,
                configuration: try JSONEncoder().encode(configuration),
                session: nil,
                onboarding: nil,
                activeExecutionID: nil
            ),
            quarantine: [],
            planDocuments: [M3PlanDocument(
                dateKey: dateKey,
                payload: try JSONEncoder().encode(plan)
            )],
            deviceIdentities: [M3DeviceIdentity(
                deviceID: identity,
                createdAt: workdayStart
            )]
        )
    }

    private static var expectedBlocks: [SelectedDayPlanBlock] {
        [
            SelectedDayPlanBlock(id: focusAID, kind: .focus, startMinute: 540, endMinute: 550, note: "Focus A"),
            SelectedDayPlanBlock(id: restAID, kind: .rest, startMinute: 550, endMinute: 553, note: "Rest A"),
            SelectedDayPlanBlock(id: focusBID, kind: .focus, startMinute: 553, endMinute: 558, note: "Focus B"),
            SelectedDayPlanBlock(id: restBID, kind: .rest, startMinute: 558, endMinute: 566, note: "Rest B"),
            SelectedDayPlanBlock(id: focusCID, kind: .focus, startMinute: 566, endMinute: 578, note: "Focus C"),
            SelectedDayPlanBlock(id: restCID, kind: .rest, startMinute: 578, endMinute: 581, note: "Rest C"),
        ]
    }

    private static func admit(_ snapshot: M3DataSnapshot) throws -> M3RuntimeScenarioAdmission {
        guard snapshot.planDocuments.count == 1,
              snapshot.planDocuments[0].dateKey == dateKey,
              snapshot.plannedOccurrences.count == expectedBlocks.count,
              Set(snapshot.plannedOccurrences.map(\.occurrenceID))
                == Set(expectedBlocks.map(\.id)),
              let runtime = snapshot.runtime,
              runtime.session == nil,
              runtime.onboarding == nil,
              snapshot.retentionState == nil,
              snapshot.quarantine.isEmpty,
              snapshot.planProposals.isEmpty,
              snapshot.deviceIdentities == [
                  M3DeviceIdentity(deviceID: runtime.deviceID, createdAt: workdayStart),
              ] else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }

        let document = snapshot.planDocuments[0]
        let plan: SelectedDayPlan
        let configuration: GentleLoopConfiguration
        do {
            plan = try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
            configuration = try JSONDecoder().decode(
                GentleLoopConfiguration.self,
                from: runtime.configuration
            )
            try plan.validate()
            try configuration.validate()
        } catch {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        guard plan.date == date,
              plan.revision == 1,
              plan.blocks == expectedBlocks,
              snapshot.plannedOccurrences.allSatisfy({ occurrence in
                  guard let block = expectedBlocks.first(where: {
                      $0.id == occurrence.occurrenceID
                  }) else { return false }
                  return occurrence.dateKey == dateKey
                      && occurrence.planRevision == 1
                      && occurrence.kind == (block.kind == .focus ? .focus : .rest)
                      && occurrence.startsAt == instant(minute: block.startMinute)
                      && occurrence.endsAt == instant(minute: block.endMinute)
                      && occurrence.anchorTimeZoneIdentifier == timeZone.identifier
              }),
              let window = try? configuration.workWindow(
                  on: date,
                  fallbackTimeZone: timeZone
              ),
              window.localDayKey == dateKey,
              window.startAt == workdayStart,
              window.endAt == workdayEnd,
              runtime.activeExecutionID
                == snapshot.actualIntervals.first(where: { $0.endedAt == nil })?.executionID,
              snapshot.actualIntervals.filter({ $0.endedAt == nil }).count <= 1,
              snapshot.actualIntervals.allSatisfy({ actual in
                  actual.workdaySnapshot.map {
                      $0.localDayKey == dateKey
                          && $0.startsAt == workdayStart
                          && $0.endsAt == workdayEnd
                          && $0.timeZoneIdentifier == timeZone.identifier
                  } ?? false
              }),
              snapshot.actionEvents.allSatisfy({
                  $0.kind == M3RestExtensionCommand.eventKind
              }) else {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        do {
            _ = try M3RuntimeActionService.inspect(snapshot: snapshot)
            _ = try M3RestExtensionLedger.commands(in: snapshot.actionEvents)
        } catch {
            throw M3RuntimeActionServiceError.unsupportedScenario
        }
        return M3RuntimeScenarioAdmission(coverages: [window])
    }

    private static func instant(minute: Int) -> Date {
        workdayStart.addingTimeInterval(Double(minute - 540) * 60)
    }

    private static func identifier(_ number: UInt64) -> UUID {
        UUID(uuidString: String(format: "A1100000-0000-0000-0000-%012llX", number))!
    }
}

@MainActor @Observable
final class M3ManualActionsLabSession {
    let identity: UUID
    let storePath: String
    let clock: TemporalLabClock

    private let repository: any M3DataRepository
    private let runtimeActionService: M3RuntimeActionService
    private let removeOwnedStore: () -> Void
    private var isClosed = false

    private(set) var snapshot: M3DataSnapshot
    private(set) var errorMessage: String?

    private init(
        identity: UUID,
        storeURL: URL,
        snapshot: M3DataSnapshot,
        repository: any M3DataRepository,
        clock: TemporalLabClock,
        removeOwnedStore: @escaping () -> Void
    ) {
        self.identity = identity
        self.storePath = storeURL.path
        self.snapshot = snapshot
        self.repository = repository
        self.clock = clock
        self.removeOwnedStore = removeOwnedStore
        runtimeActionService = M3RuntimeActionService(
            repository: repository,
            admission: M3ManualActionLabScenario.admission
        )
    }

    static func openIsolated() throws -> M3ManualActionsLabSession {
        let root = URL(
            fileURLWithPath: "/private/tmp/gentle-loop-a11-\(UUID().uuidString)",
            isDirectory: true
        )
        guard !FileManager.default.fileExists(atPath: root.path) else {
            throw TemporalLabStorageError.unsafeRoot
        }
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: false
        )
        let identity = UUID()
        let storeURL = root.appending(path: "a11.sqlite")
        var openedRepository: CoreDataM3DataRepository?
        do {
            let repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
            openedRepository = repository
            let snapshot = try M3ManualActionLabScenario.makeSnapshot(identity: identity)
            try repository.install(snapshot)
            let installedSnapshot = try repository.loadSnapshot()
            let clockSource = M3ManualActionLabClockSource(at: M3ManualActionLabScenario.initialTime)
            let clock = TemporalLabClock(source: clockSource.read)
            clock.jump(to: M3ManualActionLabScenario.initialTime)
            return M3ManualActionsLabSession(
                identity: identity,
                storeURL: storeURL,
                snapshot: installedSnapshot,
                repository: repository,
                clock: clock,
                removeOwnedStore: {
                    try? repository.shutdown()
                    try? FileManager.default.removeItem(at: root)
                }
            )
        } catch {
            try? openedRepository?.shutdown()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    var now: Date { clock.read().wallTime }
    var isActive: Bool { !isClosed }

    var currentActual: M3ActualInterval? {
        snapshot.actualIntervals.first(where: { $0.endedAt == nil })
    }

    var executionHistory: [M3ActualInterval] {
        snapshot.actualIntervals.sorted {
            if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
            return $0.executionID.uuidString < $1.executionID.uuidString
        }
    }

    var canStartFocusNow: Bool { canManuallyStart(.focus) }
    var canStartRestNow: Bool { canManuallyStart(.rest) }

    var canEndTemporary: Bool {
        guard let currentActual else { return false }
        return currentActual.plannedOccurrenceID == nil
            && (currentActual.kind == .focus || currentActual.kind == .rest)
    }

    var currentExtension: M3RestExtensionProgress? {
        guard let currentActual, currentActual.kind == .rest else { return nil }
        return try? runtimeActionService.restExtensionProgress(
            for: currentActual.executionID
        )
    }

    var extensionDeadline: Date? {
        guard let currentActual, currentActual.kind == .rest else { return nil }
        return try? runtimeActionService.restExtensionDeadline(at: now)
    }

    var availableExtensions: Set<Int> {
        runtimeActionService.availableRestExtensionSeconds(at: now)
    }

    var nextBoundaryAt: Date? {
        if let currentActual,
           currentActual.kind == .rest,
           let progress = currentExtension,
           progress.effectiveEndAt > now {
            return progress.effectiveEndAt
        }
        return nextScheduleBoundary(after: now)
    }

    func startFocusNow() throws { try startManually(.focus) }
    func startRestNow() throws { try startManually(.rest) }

    func endTemporary() throws {
        guard !isClosed, canEndTemporary else {
            throw M3RuntimeActionServiceError.invalidAction
        }
        let action = try runtimeActionService.prepare(
            .endTemporary,
            operationID: UUID(),
            at: now
        )
        _ = try runtimeActionService.apply(action)
        try refreshSnapshot()
        errorMessage = nil
    }

    func extendRest(bySeconds seconds: Int) throws {
        guard !isClosed, availableExtensions.contains(seconds),
              let currentActual else {
            throw M3RuntimeActionServiceError.invalidAction
        }
        _ = try runtimeActionService.extendRest(
            by: seconds,
            operationID: UUID(),
            at: now
        )
        guard currentActual.executionID
                == (try runtimeActionService.inspect()).currentExecutionID else {
            throw M3DataRepositoryError.staleRestExtension
        }
        try refreshSnapshot()
        errorMessage = nil
    }

    func stepClock(seconds: TimeInterval) throws {
        guard !isClosed, seconds.isFinite, seconds > 0 else { return }
        let requestedTarget = now.addingTimeInterval(seconds)
        let target = min(requestedTarget, M3ManualActionLabScenario.workdayEnd)
        var processed = 0
        while let boundary = nextBoundaryAt,
              boundary > now,
              boundary <= target,
              processed < 64 {
            clock.jump(to: boundary)
            try synchronizeToCurrentSchedule(at: boundary)
            processed += 1
        }
        clock.jump(to: target)
    }

    func advanceToNextBoundary() throws {
        guard let boundary = nextBoundaryAt, boundary > now else { return }
        try stepClock(seconds: boundary.timeIntervalSince(now))
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        removeOwnedStore()
    }

    func title(for actual: M3ActualInterval) -> String {
        guard let occurrenceID = actual.plannedOccurrenceID,
              let occurrence = snapshot.plannedOccurrences.first(where: {
                  $0.occurrenceID == occurrenceID
              }) else {
            return "Temporary"
        }
        return occurrence.title
    }

    private func canManuallyStart(_ target: M3RuntimeManualTarget) -> Bool {
        guard !isClosed,
              now >= M3ManualActionLabScenario.workdayStart,
              now < M3ManualActionLabScenario.workdayEnd else { return false }
        if let currentActual {
            guard currentActual.kind == .focus
                    || currentActual.kind == .rest
                    || currentActual.kind == .idle,
                  currentActual.kind != target.actualKind else {
                return false
            }
        } else if now != M3ManualActionLabScenario.workdayStart {
            return false
        }
        return true
    }

    private func startManually(_ target: M3RuntimeManualTarget) throws {
        guard canManuallyStart(target) else {
            throw M3RuntimeActionServiceError.invalidAction
        }
        let planKind: M3PlanKind = target == .focus ? .focus : .rest
        let occurrenceID = snapshot.plannedOccurrences.first(where: { occurrence in
            occurrence.kind == planKind
                && M3RuntimeTransitionContext.occurrenceIsEligible(
                    occurrence,
                    at: now,
                    allowingEarlyManualBinding: true
                )
        })?.occurrenceID
        let action = try runtimeActionService.prepare(
            .manualSwitch(target: target, plannedOccurrenceID: occurrenceID),
            operationID: UUID(),
            at: now,
            executionID: UUID()
        )
        _ = try runtimeActionService.apply(action)
        try refreshSnapshot()
        errorMessage = nil
    }

    private func synchronizeToCurrentSchedule(at date: Date) throws {
        if date == M3ManualActionLabScenario.workdayEnd {
            guard currentActual != nil else { return }
            let action = try runtimeActionService.prepare(
                .leaveTracking,
                operationID: UUID(),
                at: date
            )
            _ = try runtimeActionService.apply(action)
            try refreshSnapshot()
            return
        }

        let occurrence = snapshot.plannedOccurrences.first(where: {
            $0.startsAt <= date && date < $0.endsAt
        })
        let target: M3RuntimeTrackedTarget = switch occurrence?.kind {
        case .focus: .focus
        case .rest: .rest
        case nil: .idle
        }
        let occurrenceID = occurrence?.occurrenceID
        if currentActual?.kind == target.actualKind,
           currentActual?.plannedOccurrenceID == occurrenceID {
            return
        }
        guard currentActual != nil || date == M3ManualActionLabScenario.workdayStart else {
            return
        }
        let action = try runtimeActionService.prepare(
            .syncTrackedState(target: target, plannedOccurrenceID: occurrenceID),
            operationID: UUID(),
            at: date,
            executionID: UUID()
        )
        _ = try runtimeActionService.apply(action)
        try refreshSnapshot()
    }

    private func nextScheduleBoundary(after date: Date) -> Date? {
        (snapshot.plannedOccurrences.flatMap { [$0.startsAt, $0.endsAt] }
            + [M3ManualActionLabScenario.workdayEnd])
            .filter { $0 > date }
            .min()
    }

    private func refreshSnapshot() throws {
        snapshot = try repository.loadSnapshot()
    }
}

private final class M3ManualActionLabClockSource {
    private let reading: ClockReading

    init(at date: Date) {
        reading = ClockReading(
            wallTime: date,
            continuousTime: .init(scopeID: UUID(), seconds: 0)
        )
    }

    func read() -> ClockReading { reading }
}

private extension M3PlannedOccurrence {
    var title: String {
        if occurrenceID == M3ManualActionLabScenario.focusAID { return "Focus A" }
        if occurrenceID == M3ManualActionLabScenario.restAID { return "Rest A" }
        if occurrenceID == M3ManualActionLabScenario.focusBID { return "Focus B" }
        if occurrenceID == M3ManualActionLabScenario.restBID { return "Rest B" }
        if occurrenceID == M3ManualActionLabScenario.focusCID { return "Focus C" }
        if occurrenceID == M3ManualActionLabScenario.restCID { return "Rest C" }
        return kind.rawValue.capitalized
    }
}
#endif
