#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("B04 native configuration context", .serialized)
@MainActor
struct M3B04ConfigurationTests {
    @Test("appearance, unrelated Settings and compatible recurring Workday save without changing short-fold facts",
          arguments: ["America/New_York", "Australia/Lord_Howe"], [1, 2])
    func shortFoldSettings(zone: String, civilMinutes: Int) throws {
        let f = try M3B04DSTLabSession(scenario: civilMinutes == 1 ? .shortFoldOne : .shortFoldTwo, zoneIdentifier: zone)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        try f.save()
        let before = try f.repository.loadSnapshot()
        let now = f.sample.now
        let store = M3GentleLoopConfigurationStore(repository: f.repository, observationClock: { now }, timeZone: f.sample.zone)
        let current = try #require(try store.load())
        var draft = GentleLoopConfigurationDraft(current)
        draft.appearance = .light
        let candidate = try draft.configuration()
        #expect(candidate.revision == current.revision + 1)
        try store.save(candidate)
        #expect(try store.load() == candidate)
        expectOnlyConfigurationChanged(from: before, to: try f.repository.loadSnapshot())

        var unrelated = GentleLoopConfigurationDraft(candidate)
        unrelated.cadence.focusMinutes += 1
        let settings = try unrelated.configuration()
        try store.save(settings)
        #expect(try store.load() == settings)
        expectOnlyConfigurationChanged(from: before, to: try f.repository.loadSnapshot())
        let saved = try f.repository.loadSnapshot()
        #expect(throws: GentleLoopConfigurationStoreError.staleRevision) { try store.save(candidate) }
        #expect(try f.repository.loadSnapshot() == saved)

        var recurring = GentleLoopConfigurationDraft(settings)
        for index in recurring.workdays.indices { recurring.workdays[index].startMinute = 2 }
        try store.save(recurring.configuration())
        let updated = try #require(try store.load())
        #expect(updated.revision == settings.revision + 1)
        #expect(updated.appearance == .light && updated.routineCadence == settings.routineCadence)
        #expect(try updated.workday(for: f.sample.date).startMinute == 2)
        #expect(updated.workdayCalendar?.anchorTimeZoneIdentifier == zone)
        expectOnlyConfigurationChanged(from: before, to: try f.repository.loadSnapshot())
        #expect(try f.planService.load(for: f.sample.date) == f.plan)
        try f.close()
        let reopened = try CoreDataM3DataRepository.open(storeURL: f.storeURL)
        defer { try? reopened.shutdown() }
        #expect(try M3GentleLoopConfigurationStore(repository: reopened).load() == updated)
        expectOnlyConfigurationChanged(from: before, to: try reopened.loadSnapshot())
        let elapsed = try #require(before.plannedOccurrences.first).endsAt.timeIntervalSince(
            try #require(before.plannedOccurrences.first).startsAt)
        print("B04-2 Settings: \(zone) civil\(civilMinutes)m elapsed\(elapsed)s appearance/cadence/compatible recurrence/reopen saved; exact facts unchanged; stale configuration refused")
    }

    @Test("native recurring narrowing retains Workday conflict details and rolls back the complete snapshot")
    func workdayConflict() throws {
        let f = try M3B04DSTLabSession(scenario: .shortFoldTwo)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        try f.save()
        let now = f.sample.now
        let store = M3GentleLoopConfigurationStore(repository: f.repository, observationClock: { now }, timeZone: f.sample.zone)
        let current = try #require(try store.load()), before = try f.repository.loadSnapshot()
        var draft = GentleLoopConfigurationDraft(current)
        for index in draft.workdays.indices { draft.workdays[index].startMinute = f.sample.upperMinute }
        #expect(throws: GentleLoopConfigurationStoreError.workdayConflicts([.init(date: f.plan.date, blocks: f.plan.blocks)])) {
            try store.save(draft.configuration())
        }
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try store.load() == current)
        print("B04-2 Settings: native recurring narrowing refused with exact date/block conflict; complete snapshot unchanged")
    }

    @Test("native transaction helper refuses nil/foreign evidence, forged elapsed/UTC, anchor and document mismatches",
          arguments: ["nil", "foreign", "ordinary", "UTC", "anchor", "date", "orphan"])
    func invalidContext(change: String) throws {
        let f = try M3B04DSTLabSession(scenario: .shortFoldTwo)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        try f.save()
        let before = try f.repository.loadSnapshot(), old = try #require(f.plan.blocks.first)
        let row = try #require(before.plannedOccurrences.first)
        let block = SelectedDayPlanBlock(id: old.id, kind: old.kind,
            startMinute: change == "ordinary" ? 600 : old.startMinute,
            endMinute: change == "ordinary" ? 602 : old.endMinute, note: old.note)
        let evidence: SelectedDayPlanResolutionEvidence? = change == "nil" ? nil : .init(
            anchorTimeZoneIdentifier: change == "anchor" ? "Europe/London" : f.sample.zone.identifier,
            timeZoneDatabaseVersion: change == "foreign" ? f.sample.databaseVersion + "-foreign" : f.sample.databaseVersion)
        let plan = SelectedDayPlan(date: f.plan.date, revision: f.plan.revision, blocks: [block], resolutionEvidence: evidence)
        let start = try SelectedDayPlanTime.instant(on: plan.date, minute: block.startMinute, in: f.sample.zone)
        let end = try SelectedDayPlanTime.instant(on: plan.date, minute: block.endMinute, in: f.sample.zone)
        let forged = M3PlannedOccurrence(occurrenceID: row.occurrenceID, dateKey: row.dateKey, planRevision: row.planRevision,
            kind: row.kind, startsAt: change == "UTC" ? start.addingTimeInterval(60) : start,
            endsAt: end, anchorTimeZoneIdentifier: row.anchorTimeZoneIdentifier)
        let documents = [M3PlanDocument(dateKey: change == "date" ? plan.date.storageKey + "-invalid" : plan.date.storageKey,
                                       payload: try JSONEncoder().encode(plan))]
        let occurrences = change == "orphan" ? [forged, M3PlannedOccurrence(occurrenceID: UUID(),
            dateKey: "2026-11-02", planRevision: row.planRevision, kind: row.kind, startsAt: start, endsAt: end,
            anchorTimeZoneIdentifier: row.anchorTimeZoneIdentifier)] : [forged]
        let current = try #require(try M3GentleLoopConfigurationStore(repository: f.repository).load())
        var draft = GentleLoopConfigurationDraft(current); draft.appearance = .light
        let candidate = try draft.configuration()
        do {
            // Supply malformed candidates to the production helper within the
            // existing writer transaction. No corruption hook or invalid store
            // installation is added merely to reach this fail-closed boundary.
            try f.repository.mutateWorkdayConfiguration { _, _, _, _ in
                try WorkdayMutationPolicy.validateNativePlans(documents, occurrences: occurrences, within: candidate)
                return try JSONEncoder().encode(candidate)
            }
            Issue.record("Invalid native configuration context was accepted: \(change)")
        } catch {
            switch change {
            case "nil", "ordinary":
                #expect(error as? SelectedDayPlanValidationError == .durationBelowMinimum(block.id))
            case "foreign":
                #expect(error as? M3SelectedDayResolutionError == .historicalDatabase(
                    recorded: f.sample.databaseVersion + "-foreign", current: f.sample.databaseVersion))
            default:
                #expect(error as? M3DataRepositoryError == .inconsistentPlanProjection)
            }
        }
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try f.planService.load(for: plan.date) == f.plan)
        print("B04-2 Settings: native transaction rejected \(change) context; complete snapshot unchanged")
    }

    @Test("existing civil-valid spring 120s rows remain configurable with legacy nil or current evidence",
          arguments: [false, true])
    func retainedShortFacts(evidenced: Bool) throws {
        let f = try M3B04DSTLabSession(scenario: .spanningGap)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        let block = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: f.sample.lowerMinute - 1,
                                        endMinute: f.sample.upperMinute + 1, note: "Supported persisted short fact")
        let plan = SelectedDayPlan(date: f.sample.date, revision: 1, blocks: [block], resolutionEvidence: evidenced ? .init(
            anchorTimeZoneIdentifier: f.sample.zone.identifier, timeZoneDatabaseVersion: f.sample.databaseVersion) : nil)
        let row = M3PlannedOccurrence(occurrenceID: block.id, dateKey: plan.date.storageKey, planRevision: plan.revision, kind: .focus,
            startsAt: try SelectedDayPlanTime.instant(on: plan.date, minute: block.startMinute, in: f.sample.zone),
            endsAt: try SelectedDayPlanTime.instant(on: plan.date, minute: block.endMinute, in: f.sample.zone),
            anchorTimeZoneIdentifier: f.sample.zone.identifier)
        #expect(row.endsAt.timeIntervalSince(row.startsAt) == 120)
        try plan.validate()
        try f.repository.install(.init(plannedOccurrences: [row], actualIntervals: [], runtime: f.snapshot.runtime, quarantine: [],
            planDocuments: [.init(dateKey: plan.date.storageKey, payload: try JSONEncoder().encode(plan))],
            deviceIdentities: f.snapshot.deviceIdentities))
        let before = try f.repository.loadSnapshot(), now = f.sample.now
        let store = M3GentleLoopConfigurationStore(repository: f.repository, observationClock: { now }, timeZone: f.sample.zone)
        let current = try #require(try store.load())
        var draft = GentleLoopConfigurationDraft(current); draft.appearance = .dark
        let candidate = try draft.configuration()
        try store.save(candidate)
        #expect(try store.load() == candidate)
        expectOnlyConfigurationChanged(from: before, to: try f.repository.loadSnapshot())
        #expect(try f.planService.load(for: plan.date) == plan)
        try f.close()
        let reopened = try CoreDataM3DataRepository.open(storeURL: f.storeURL)
        defer { try? reopened.shutdown() }
        #expect(try M3GentleLoopConfigurationStore(repository: reopened).load() == candidate)
        expectOnlyConfigurationChanged(from: before, to: try reopened.loadSnapshot())
        print("B04-2 Settings: old spring 120s/civil-valid fact with \(evidenced ? "current" : "nil") evidence saved/reopened; exact facts unchanged")
    }

    private func expectOnlyConfigurationChanged(from before: M3DataSnapshot, to after: M3DataSnapshot) {
        // Compare every snapshot field, replacing only the configuration bytes.
        let runtime = after.runtime.map { value in
            M3RuntimeState(deviceID: value.deviceID, configuration: before.runtime?.configuration ?? Data(),
                session: value.session, onboarding: value.onboarding, activeExecutionID: value.activeExecutionID,
                sessionRevision: value.sessionRevision)
        }
        let normalized = M3DataSnapshot(plannedOccurrences: after.plannedOccurrences, actualIntervals: after.actualIntervals,
            runtime: runtime, quarantine: after.quarantine, planDocuments: after.planDocuments,
            reminderDocuments: after.reminderDocuments, actionReceipts: after.actionReceipts,
            lifecycleIntervals: after.lifecycleIntervals, actionEvents: after.actionEvents,
            deviceIdentities: after.deviceIdentities, retentionState: after.retentionState, planProposals: after.planProposals)
        #expect(normalized == before)
    }
}
#endif
