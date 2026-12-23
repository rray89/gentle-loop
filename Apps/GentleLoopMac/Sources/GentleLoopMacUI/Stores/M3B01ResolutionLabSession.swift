#if DEBUG
import Foundation
import Observation
import GentleLoopCore

/// Real production commands, private persisted authorities, and a fixed clock.
/// Device context is only an injected fallback; the persisted calendar owns time.
@MainActor @Observable
final class M3B01ResolutionLabSession {
    private(set) var deviceTimeZone = M3B01ResolutionLabScenario.vancouver
    private(set) var plan: SelectedDayPlan
    private(set) var snapshot: M3DataSnapshot
    private(set) var timeline: M3TodayTimelineProjection?
    private(set) var planService: PlanCommandService
    private(set) var generation = 0
    private(set) var isOpen = true
    private(set) var tokyoExample: TokyoExample?
    var status: String?

    @ObservationIgnored private let authority: M3B01ResolutionLabAuthority
    @ObservationIgnored private let initialWorkday: FutureWorkdayEditSnapshot
    let referenceOccurrence: M3PlannedOccurrence
    let referenceEvidence: SelectedDayPlanResolutionEvidence

    struct TokyoExample {
        let plan: SelectedDayPlan
        let occurrence: M3PlannedOccurrence
        let storeURL: URL
    }

    var storeURL: URL { authority.storeURL }
    var rootURL: URL { authority.root }
    var anchorIdentifier: String { referenceEvidence.anchorTimeZoneIdentifier }
    var occurrences: [M3PlannedOccurrence] {
        snapshot.plannedOccurrences.filter { $0.dateKey == plan.date.storageKey }
    }
    var canTryStaleWorkday: Bool { isOpen && plan != initialWorkday.plan }

    static func openIsolated() throws -> M3B01ResolutionLabSession {
        let authority = try M3B01ResolutionLabAuthority(anchor: M3B01ResolutionLabScenario.vancouver)
        do {
            let service = try authority.plans(device: M3B01ResolutionLabScenario.vancouver)
            let date = M3B01ResolutionLabScenario.date
            _ = try service.save(blocks: [M3B01ResolutionLabScenario.block()], for: date,
                                 expectedRevision: 0, within: service.workday(for: date))
            return try Self(authority: authority)
        } catch {
            try? authority.repository.shutdown()
            throw error
        }
    }

    private init(authority: M3B01ResolutionLabAuthority) throws {
        let service = try authority.plans(device: M3B01ResolutionLabScenario.vancouver)
        let savedPlan = try service.load(for: M3B01ResolutionLabScenario.date)
        let savedSnapshot = try authority.repository.loadSnapshot()
        guard let evidence = savedPlan.resolutionEvidence,
              let occurrence = savedSnapshot.plannedOccurrences.first, savedSnapshot.plannedOccurrences.count == 1 else {
            throw LabError.evidenceUnavailable
        }
        self.authority = authority
        planService = service
        plan = savedPlan
        snapshot = savedSnapshot
        initialWorkday = try authority.workdays(device: M3B01ResolutionLabScenario.vancouver).load(for: savedPlan.date)
        referenceEvidence = evidence
        referenceOccurrence = occurrence
        try refresh()
        status = "Saved Vancouver plan through production commands. Record its revision, block ID and UTC below."
    }

    func simulateTokyoDevice() throws {
        let before = snapshot
        deviceTimeZone = M3B01ResolutionLabScenario.tokyo
        try refresh()
        guard snapshot == before, plan.resolutionEvidence == referenceEvidence else { throw LabError.changedEvidence }
        status = "Verified travel: anchor, version, revision, IDs and UTC are unchanged. Only injected device context changed."
    }

    func reopenAndVerify() throws {
        let before = snapshot
        isOpen = false
        try authority.reopen()
        try refresh()
        let returned = try planService.save(blocks: plan.blocks, for: plan.date,
            expectedRevision: plan.revision, within: planService.workday(for: plan.date))
        try refresh()
        guard returned == plan, snapshot == before else { throw LabError.changedEvidence }
        status = "Verified reopen and no-op save: durable plan, revision, IDs, anchor, version and UTC are equal."
    }

    func editFutureNote() throws {
        guard isOpen, let block = plan.blocks.first, plan.blocks.count == 1 else { throw LabError.requiresOneBlock }
        let before = plan
        let priorOccurrences = occurrences
        let edited = SelectedDayPlanBlock(id: block.id, kind: block.kind, startMinute: block.startMinute,
            endMinute: block.endMinute, note: block.note == "Edited after travel" ? "Travel example" : "Edited after travel",
            startPolicyOverride: block.startPolicyOverride, askFirstGraceOverride: block.askFirstGraceOverride)
        let committed = try planService.save(blocks: [edited], for: plan.date,
            expectedRevision: plan.revision, within: planService.workday(for: plan.date))
        try refresh()
        guard committed == plan, plan.revision == before.revision + 1,
              plan.resolutionEvidence == before.resolutionEvidence,
              sameInstantsAndIdentity(priorOccurrences, occurrences) else { throw LabError.changedEvidence }
        status = "Verified legal future edit: revision +1; note changed; anchor, version, block ID and UTC stayed equal."
    }

    func deleteLastBlock() throws {
        guard isOpen, let block = plan.blocks.first, plan.blocks.count == 1 else { throw LabError.requiresOneBlock }
        let evidence = plan.resolutionEvidence
        let deletion = try planService.delete(block, for: plan.date, expectedRevision: plan.revision,
                                              within: planService.workday(for: plan.date))
        try refresh()
        guard deletion.plan == plan, plan.blocks.isEmpty, occurrences.isEmpty,
              plan.resolutionEvidence == evidence else { throw LabError.changedEvidence }
        status = "Verified empty plan: no occurrence rows remain; the persisted Vancouver anchor and database version remain. Reopen before adding."
    }

    func addFutureBlock() throws {
        guard isOpen, plan.blocks.isEmpty, plan.resolutionEvidence != nil else { throw LabError.requiresEmptyPlan }
        let committed = try planService.save(blocks: [M3B01ResolutionLabScenario.block()], for: plan.date,
            expectedRevision: plan.revision, within: planService.workday(for: plan.date))
        try refresh()
        guard committed == plan, plan.resolutionEvidence == referenceEvidence,
              let occurrence = occurrences.first, occurrences.count == 1,
              occurrence.occurrenceID != referenceOccurrence.occurrenceID,
              occurrence.startsAt == referenceOccurrence.startsAt, occurrence.endsAt == referenceOccurrence.endsAt,
              occurrence.anchorTimeZoneIdentifier == referenceOccurrence.anchorTimeZoneIdentifier else { throw LabError.changedEvidence }
        status = "Verified re-add: a new block ID resolves to the original Vancouver UTC interval, even with Tokyo device context."
    }

    func tryStaleWorkdaySave() throws {
        guard canTryStaleWorkday else { throw LabError.editBeforeStaleCheck }
        let before = try authority.repository.loadSnapshot()
        do {
            try authority.workdays(device: deviceTimeZone).save(
                .init(isEnabled: true, startMinute: 540, endMinute: 1_080), replacing: initialWorkday)
        } catch FutureWorkdayError.staleSnapshot {
            try refresh()
            guard snapshot == before else { throw LabError.changedEvidence }
            status = "Verified stale Workday snapshot refusal: the complete persisted snapshot is unchanged."
            return
        }
        throw LabError.staleWriteAccepted
    }

    func loadTokyoExample() throws {
        let tokyo = try M3B01ResolutionLabAuthority(anchor: M3B01ResolutionLabScenario.tokyo)
        defer { try? tokyo.repository.shutdown() }
        let service = try tokyo.plans(device: deviceTimeZone)
        let date = M3B01ResolutionLabScenario.date
        let committed = try service.save(blocks: [M3B01ResolutionLabScenario.block()], for: date,
                                        expectedRevision: 0, within: service.workday(for: date))
        let saved = try service.load(for: date)
        let rows = try tokyo.repository.loadSnapshot().plannedOccurrences
        guard committed == saved, let occurrence = rows.first, rows.count == 1,
              saved.resolutionEvidence?.anchorTimeZoneIdentifier == M3B01ResolutionLabScenario.tokyo.identifier,
              saved.resolutionEvidence?.timeZoneDatabaseVersion == referenceEvidence.timeZoneDatabaseVersion,
              occurrence.startsAt != referenceOccurrence.startsAt else { throw LabError.changedEvidence }
        try tokyo.repository.shutdown()
        tokyoExample = .init(plan: saved, occurrence: occurrence, storeURL: tokyo.storeURL)
        status = "Verified separate Tokyo authority: same date and 09:00–10:00 wall time, different UTC instant."
    }

    func refreshAfterScheduleEdit() throws {
        try refresh()
        status = "Production Schedule saved. The evidence below was reloaded from this private repository."
    }

    func close() throws {
        try authority.repository.shutdown()
        isOpen = false
    }

    private func refresh() throws {
        let service = try authority.plans(device: deviceTimeZone)
        let latestPlan = try service.load(for: M3B01ResolutionLabScenario.date)
        let latest = try authority.repository.loadSnapshot()
        guard let runtime = latest.runtime else { throw LabError.evidenceUnavailable }
        let configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
        let zone = try authority.workdays(device: deviceTimeZone).anchorTimeZone()
        guard let window = try configuration.workWindow(on: latestPlan.date, fallbackTimeZone: zone) else {
            throw LabError.evidenceUnavailable
        }
        let day = try M3TodayTimelineDay(dateKey: latestPlan.date.storageKey, timeZoneIdentifier: zone.identifier,
            workday: .init(ruleID: window.ruleID, ruleRevision: window.ruleRevision, localDayKey: window.localDayKey,
                          startsAt: window.startAt, endsAt: window.endAt, timeZoneIdentifier: window.timeZoneIdentifier))
        let projection = try M3TodayTimelineProjector.project(snapshot: latest, day: day, observedAt: M3B01ResolutionLabScenario.now)
        planService = service
        plan = latestPlan
        snapshot = latest
        timeline = projection
        isOpen = true
        generation += 1
    }

    private func sameInstantsAndIdentity(_ left: [M3PlannedOccurrence], _ right: [M3PlannedOccurrence]) -> Bool {
        guard left.count == right.count else { return false }
        return left.allSatisfy { source in
            right.contains { $0.occurrenceID == source.occurrenceID && $0.startsAt == source.startsAt
                && $0.endsAt == source.endsAt && $0.kind == source.kind
                && $0.anchorTimeZoneIdentifier == source.anchorTimeZoneIdentifier }
        }
    }

    enum LabError: Error, LocalizedError {
        case evidenceUnavailable, changedEvidence, requiresOneBlock, requiresEmptyPlan, editBeforeStaleCheck, staleWriteAccepted
        var errorDescription: String? {
            switch self {
            case .evidenceUnavailable: "Required persisted resolution evidence is unavailable."
            case .changedEvidence: "The persisted evidence did not match the expected comparison. Inspect the current records below."
            case .requiresOneBlock: "This guided step requires exactly one future block. Load a fresh example."
            case .requiresEmptyPlan: "Delete the final block before adding a new block."
            case .editBeforeStaleCheck: "Edit the future note before testing the old Workday snapshot."
            case .staleWriteAccepted: "The stale Workday write unexpectedly succeeded."
            }
        }
    }
}
#endif
