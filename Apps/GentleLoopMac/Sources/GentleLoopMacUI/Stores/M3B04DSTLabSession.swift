#if DEBUG
import Foundation
import Observation
import GentleLoopCore

/// A new UUID authority per example; no live/shared Lab repository, clock,
/// notification, execution producer or caller-controlled database provider.
@MainActor @Observable
final class M3B04DSTLabSession {
    let sample: M3B04DSTLabSample
    let rootURL: URL
    let storeURL: URL
    private(set) var repository: CoreDataM3DataRepository
    private(set) var planService: PlanCommandService
    private(set) var editor: ScheduleBlockInspector?
    private(set) var plan: SelectedDayPlan
    private(set) var snapshot: M3DataSnapshot
    private(set) var timeline: M3TodayTimelineProjection?
    private(set) var goals: M3TodayGoalsProjection?
    private(set) var isOpen = true
    var status = "Private example ready. Edit the production Inspector below."

    init(scenario: M3B04DSTLabSample.Scenario, zoneIdentifier: String = "America/New_York") throws {
        sample = try .sample(zoneIdentifier: zoneIdentifier, gap: scenario.isGap)
        rootURL = FileManager.default.temporaryDirectory.appending(path: "gentle-loop-b04-" + UUID().uuidString)
        storeURL = rootURL.appending(path: "b04-dst.sqlite")
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
        let repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
        self.repository = repository
        do {
            let rules = Weekday.allCases.map {
                WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: true,
                    localStartTime: .init(hour: 0, minute: 1), localEndTime: .init(hour: 0, minute: 0))
            }
            let configuration = GentleLoopConfiguration(workdayRules: rules, routineCadence: .recommended,
                scheduleRules: [], workdayCalendar: .init(anchorTimeZoneIdentifier: sample.zone.identifier, baselineRules: rules))
            try configuration.validate()
            let identity = UUID()
            try repository.install(.init(plannedOccurrences: [], actualIntervals: [],
                runtime: .init(deviceID: identity, configuration: try JSONEncoder().encode(configuration),
                               session: nil, onboarding: nil, activeExecutionID: nil),
                quarantine: [], deviceIdentities: [.init(deviceID: identity, createdAt: sample.now)]))
            let service = Self.service(repository, sample: sample)
            planService = service
            plan = try service.load(for: sample.date)
            snapshot = try repository.loadSnapshot()
            let minutes = sample.minutes(for: scenario)
            editor = ScheduleBlockInspector(service: planService, plan: plan, workday: try planService.workday(for: sample.date),
                timeZone: sample.zone, now: sample.now,
                draft: .init(id: UUID(), title: scenario.rawValue, kind: .focus,
                             start: .init(minute: minutes.start), end: .init(minute: minutes.end), endsAtDayBoundary: false))
            try refresh()
        } catch {
            try? repository.shutdown()
            throw error
        }
    }

    private static func service(_ repository: CoreDataM3DataRepository, sample: M3B04DSTLabSample) -> PlanCommandService {
        let now = sample.now
        return .init(store: M3SelectedDayPlanStore(repository: repository, timeZone: sample.zone, observationClock: { now }),
            workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(
                configurationStore: M3GentleLoopConfigurationStore(repository: repository)),
            editPolicy: .unstarted(now: { now }, timeZoneIdentifier: sample.zone.identifier))
    }

    func save() throws {
        guard isOpen, let editor else { return }
        let before = try repository.loadSnapshot()
        guard editor.save() else {
            guard try repository.loadSnapshot() == before else { throw LabError.changedEvidence }
            status = "Save refused; draft retained and complete store unchanged."
            return
        }
        self.editor = nil
        try refresh()
        status = "Saved one block through production authoring. Inspect UTC, identity and elapsed time below."
    }

    func verifyRejectedDraft() throws {
        guard isOpen, let editor, !editor.canSave else { throw LabError.expectedInvalidDraft }
        let draft = editor.draft
        let before = try repository.loadSnapshot()
        try save()
        guard self.editor?.draft == draft, try repository.loadSnapshot() == before else { throw LabError.changedEvidence }
    }

    func editSavedBlock() throws {
        guard isOpen, let block = plan.blocks.first else { return }
        editor = ScheduleBlockInspector(service: planService, plan: plan, workday: try planService.workday(for: sample.date),
            timeZone: sample.zone, now: sample.now,
            draft: .init(id: block.id, title: block.note, kind: block.kind,
                         start: .init(minute: block.startMinute), end: .init(minute: block.endMinute),
                         endsAtDayBoundary: block.endMinute == 1_440), original: block)
    }

    func cancelDraft() { editor = nil }

    func deleteSavedBlock() throws {
        guard isOpen, let editor, editor.delete() else { return }
        self.editor = nil
        try refresh()
        status = "Deleted through production commands; the empty plan retains its B01 resolution evidence."
    }

    func reopenAndVerify() throws {
        guard isOpen, editor == nil, plan.blocks.count == 1 else { throw LabError.saveBeforeReopen }
        let before = snapshot
        isOpen = false
        try repository.shutdown()
        guard FileManager.default.fileExists(atPath: storeURL.path) else { throw M3DataRepositoryError.storeUnavailable }
        repository = try CoreDataM3DataRepository.open(storeURL: storeURL)
        planService = Self.service(repository, sample: sample)
        let reloaded = try planService.load(for: sample.date)
        let noOp = try planService.save(blocks: reloaded.blocks, for: sample.date, expectedRevision: reloaded.revision,
                                      within: planService.workday(for: sample.date))
        try refresh()
        guard noOp == plan, snapshot == before else { throw LabError.changedEvidence }
        isOpen = true
        status = "Reopened the same store; no-op Save kept the complete snapshot, one occurrence, revision, v1 evidence and UTC unchanged."
    }

    func close() throws {
        try repository.shutdown()
        editor = nil
        isOpen = false
    }

    private func refresh() throws {
        plan = try planService.load(for: sample.date)
        snapshot = try repository.loadSnapshot()
        guard let runtime = snapshot.runtime else { throw LabError.changedEvidence }
        let configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
        guard let window = try configuration.workWindow(on: sample.date, fallbackTimeZone: sample.zone) else { throw LabError.changedEvidence }
        let day = try M3TodayTimelineDay(dateKey: sample.date.storageKey, timeZoneIdentifier: sample.zone.identifier,
            workday: .init(ruleID: window.ruleID, ruleRevision: window.ruleRevision, localDayKey: window.localDayKey,
                          startsAt: window.startAt, endsAt: window.endAt, timeZoneIdentifier: window.timeZoneIdentifier))
        timeline = try M3TodayTimelineProjector.project(snapshot: snapshot, day: day, observedAt: sample.now)
        goals = try M3TodayGoalsProjector.project(snapshot: snapshot, day: day, observedAt: sample.now)
    }

    enum LabError: Error, LocalizedError {
        case changedEvidence, expectedInvalidDraft, saveBeforeReopen
        var errorDescription: String? {
            switch self {
            case .changedEvidence: "The stored evidence did not match the expected comparison."
            case .expectedInvalidDraft: "This check requires an invalid draft."
            case .saveBeforeReopen: "Save one block and finish editing before reopening."
            }
        }
    }
}
#endif
