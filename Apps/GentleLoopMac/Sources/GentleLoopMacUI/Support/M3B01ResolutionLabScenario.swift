#if DEBUG
import Foundation
import GentleLoopCore

/// Every B01 example owns a new authority. No live or shared Lab paths are read.
enum M3B01ResolutionLabScenario {
    static let date = SelectedDayPlanDate(year: 2026, month: 10, day: 7)
    static let now = ISO8601DateFormatter().date(from: "2026-10-05T15:00:00Z")!
    static let vancouver = TimeZone(identifier: "America/Vancouver")!
    static let tokyo = TimeZone(identifier: "Asia/Tokyo")!

    static func block() -> SelectedDayPlanBlock {
        .init(id: UUID(), kind: .focus, startMinute: 540, endMinute: 600, note: "Travel example")
    }

    static func seed(anchor: TimeZone) throws -> M3DataSnapshot {
        let rules = Weekday.allCases.map {
            WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: true,
                        localStartTime: .init(hour: 9, minute: 0), localEndTime: .init(hour: 17, minute: 0))
        }
        let configuration = GentleLoopConfiguration(workdayRules: rules, routineCadence: .recommended,
            scheduleRules: [], workdayCalendar: .init(anchorTimeZoneIdentifier: anchor.identifier, baselineRules: rules))
        try configuration.validate()
        let identity = UUID()
        return .init(plannedOccurrences: [], actualIntervals: [],
            runtime: .init(deviceID: identity, configuration: try JSONEncoder().encode(configuration),
                           session: nil, onboarding: nil, activeExecutionID: nil),
            quarantine: [], deviceIdentities: [.init(deviceID: identity, createdAt: now)])
    }
}

@MainActor
final class M3B01ResolutionLabAuthority {
    let root: URL
    let storeURL: URL
    private(set) var repository: CoreDataM3DataRepository

    init(anchor: TimeZone) throws {
        root = FileManager.default.temporaryDirectory.appending(path: "gentle-loop-b01-" + UUID().uuidString)
        storeURL = root.appending(path: "b01-resolution.sqlite")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
        do {
            try repository.install(M3B01ResolutionLabScenario.seed(anchor: anchor))
        } catch {
            try? repository.shutdown()
            throw error
        }
    }

    func workdays(device: TimeZone) -> FutureWorkdayService {
        .init(repository: repository, clock: { M3B01ResolutionLabScenario.now }, timeZone: device)
    }

    func plans(device: TimeZone) throws -> PlanCommandService {
        let anchor = try workdays(device: device).anchorTimeZone()
        return .init(
            store: M3SelectedDayPlanStore(repository: repository, timeZone: anchor,
                                        observationClock: { M3B01ResolutionLabScenario.now }),
            workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(
                configurationStore: M3GentleLoopConfigurationStore(repository: repository)),
            editPolicy: .unstarted(now: { M3B01ResolutionLabScenario.now }, timeZoneIdentifier: anchor.identifier))
    }

    func reopen() throws {
        try repository.shutdown()
        // A requested reopen must not silently manufacture another authority.
        guard FileManager.default.fileExists(atPath: storeURL.path) else { throw M3DataRepositoryError.storeUnavailable }
        repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
    }
}
#endif
