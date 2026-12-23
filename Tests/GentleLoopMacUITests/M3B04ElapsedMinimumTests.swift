#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("B04 native elapsed minimum", .serialized)
@MainActor
struct M3B04ElapsedMinimumTests {
    @Test("one- and two-civil-minute first folds save/edit/reopen through native Inspector and Today",
          arguments: ["America/New_York", "Australia/Lord_Howe"], [1, 2])
    func shortCivilFold(zone: String, civilMinutes: Int) throws {
        let f = try M3B04DSTLabSession(scenario: civilMinutes == 1 ? .shortFoldOne : .shortFoldTwo, zoneIdentifier: zone)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        let editor = try #require(f.editor)
        editor.draft.start = .init(minute: f.sample.upperMinute - 1)
        editor.draft.end = .init(minute: f.sample.upperMinute - 1 + civilMinutes)
        let seconds = Double(civilMinutes * 60 + f.sample.beforeOffset - f.sample.afterOffset)
        #expect(editor.duration == Int(seconds / 60))
        #expect(editor.validationMessage == nil)
        #expect(editor.canSave)
        try f.save()
        let row = try #require(f.snapshot.plannedOccurrences.first)
        #expect(row.occurrenceID == editor.draft.id)
        #expect(row.endsAt.timeIntervalSince(row.startsAt) == seconds)
        #expect(f.goals?.plannedFocusSeconds == seconds)
        let segment = try #require(f.timeline?.planned.first)
        #expect(segment.start == row.startsAt && segment.end == row.endsAt)
        try f.plan.validateStructure(within: f.planService.workday(for: f.sample.date))
        #expect(throws: SelectedDayPlanValidationError.durationBelowMinimum(editor.draft.id)) { try f.plan.validate() }
        try CoreDataM3DataRepository.validateHistorySnapshot(f.snapshot)
        let before = f.snapshot
        try f.reopenAndVerify()
        #expect(f.snapshot == before)
        try f.editSavedBlock()
        #expect(f.editor?.canSave == true)
        #expect(f.editor?.draft.id == row.occurrenceID)
        try f.save()
        #expect(f.snapshot == before)
        try f.editSavedBlock()
        let edited = try #require(f.editor)
        edited.draft.title = "Title only"
        try f.save()
        let updated = try #require(f.snapshot.plannedOccurrences.first)
        #expect(updated.occurrenceID == row.occurrenceID && updated.startsAt == row.startsAt && updated.endsAt == row.endsAt)
        #expect(f.plan.resolutionEvidence?.timeZoneDatabaseVersion == f.sample.databaseVersion)
        try f.reopenAndVerify()
        print("B04-2 native: \(zone) tzdb=\(f.sample.databaseVersion) civil=\(civilMinutes)m elapsed=\(Int(seconds))s Save/Edit/Reopen exact ID/UTC/Today")
    }

    @Test("actual create factory fills a short first-fold blank using the previous exact End",
          arguments: ["America/New_York", "Australia/Lord_Howe"], [1, 2])
    func factoryFold(zone: String, civilMinutes: Int) throws {
        let f = try M3B04DSTLabSession(scenario: .spanningFold, zoneIdentifier: zone)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        let start = f.sample.upperMinute - 1, end = start + civilMinutes
        let neighbors = [
            SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: f.sample.lowerMinute - 30, endMinute: start, note: "Previous"),
            SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: end, endMinute: end + 10, note: "Next")]
        let workday = try f.planService.workday(for: f.sample.date)
        let plan = try f.planService.save(blocks: neighbors, for: f.sample.date, expectedRevision: 0, within: workday)
        let day = try day(f, plan: plan, workday: workday)
        let editor = try #require(ScheduleBlockInspector.create(service: f.planService, day: day,
            at: Double(start) + 0.2, timeZone: f.sample.zone, now: f.sample.now))
        #expect(editor.draft.start.minute == start && editor.draft.endMinute == end)
        #expect(editor.draft.kind == nil && !editor.canSave)
        editor.draft.kind = .focus
        #expect(editor.canSave)
        #expect(editor.save())
        let snapshot = try f.repository.loadSnapshot()
        let row = try #require(snapshot.plannedOccurrences.first { $0.occurrenceID == editor.draft.id })
        #expect(row.endsAt.timeIntervalSince(row.startsAt) == Double(civilMinutes * 60 + f.sample.beforeOffset - f.sample.afterOffset))
        #expect(snapshot.plannedOccurrences.count == 3)
    }

    @Test("automatic creation refuses truncated short elapsed and non-resolvable End without a draft")
    func factoryRefusal() throws {
        let f = try M3B04DSTLabSession(scenario: .spanningGap)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        let before = try f.repository.loadSnapshot()
        let full = try day(f, plan: f.plan, workday: f.planService.workday(for: f.sample.date))
        #expect(ScheduleBlockInspector.create(service: f.planService, day: full, at: Double(f.sample.lowerMinute - 10),
            timeZone: f.sample.zone, now: f.sample.now) == nil, "The default End falls in the gap; no automatically invalid draft")
        #expect(ScheduleBlockInspector.create(service: f.planService, day: full, at: Double(f.sample.midpoint),
            timeZone: f.sample.zone, now: f.sample.now) == nil)
        let truncated = try day(f, plan: f.plan, workday: .init(isEnabled: true, startMinute: 600, endMinute: 602))
        #expect(ScheduleBlockInspector.create(service: f.planService, day: truncated, at: 600,
            timeZone: f.sample.zone, now: f.sample.now) == nil)
        #expect(try f.repository.loadSnapshot() == before)
    }

    @Test("structure keeps civil legality while direct native writers enforce elapsed minimum")
    func authoringRefusal() throws {
        let f = try M3B04DSTLabSession(scenario: .spanningFold)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        let workday = try f.planService.workday(for: f.sample.date)
        let before = try f.repository.loadSnapshot()
        for start in [f.sample.lowerMinute + 5, 600] {
            let block = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: start, endMinute: start + 2, note: "Short first or ordinary")
            let plan = SelectedDayPlan(date: f.sample.date, revision: 1, blocks: [block])
            try plan.validateStructure(within: workday)
            #expect(throws: SelectedDayPlanValidationError.durationBelowMinimum(block.id)) { try plan.validate() }
            #expect(throws: PlanCommandServiceError.invalidPlan(.durationBelowMinimum(block.id))) {
                try f.planService.save(blocks: [block], for: plan.date, expectedRevision: 0, within: workday)
            }
            let adapter = M3SelectedDayPlanStore(repository: f.repository, timeZone: f.sample.zone)
            #expect(throws: PlanCommandServiceError.invalidPlan(.durationBelowMinimum(block.id))) {
                try adapter.replace(plan, expectedRevision: 0, validating: { _ in })
            }
            #expect(try f.repository.loadSnapshot() == before)
        }
        let id = UUID()
        for end in [119, 118, 1_441] {
            let plan = SelectedDayPlan(date: f.sample.date, revision: 1, blocks: [
                .init(id: id, kind: .focus, startMinute: 119, endMinute: end, note: "Bad geometry")])
            #expect(throws: SelectedDayPlanValidationError.invalidRange(id)) { try plan.validateStructure() }
        }
        let a = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 119, endMinute: 121, note: "Fold")
        let b = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 120, endMinute: 125, note: "Overlap")
        #expect(throws: PlanCommandServiceError.invalidPlan(.overlap(a.id, b.id))) {
            try f.planService.save(blocks: [a, b], for: f.sample.date, expectedRevision: 0, within: workday)
        }
        #expect(throws: SelectedDayPlanValidationError.outsideWorkday(a.id)) {
            try SelectedDayPlan(date: f.sample.date, revision: 1, blocks: [a]).validateStructure(
                within: .init(isEnabled: true, startMinute: 120, endMinute: 130))
        }
        #expect(try f.repository.loadSnapshot() == before)
    }

    @Test("strict install and history reject legacy nil, foreign, forged short UTC and mismatched rows",
          arguments: ["nil", "foreign", "ordinary", "UTC"])
    func readerRefusal(change: String) throws {
        let f = try M3B04DSTLabSession(scenario: .shortFoldTwo)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        try f.save()
        let before = f.snapshot, old = try #require(f.plan.blocks.first), row = try #require(before.plannedOccurrences.first)
        let block = SelectedDayPlanBlock(id: old.id, kind: old.kind,
            startMinute: change == "ordinary" ? 600 : old.startMinute,
            endMinute: change == "ordinary" ? 602 : old.endMinute, note: old.note)
        let evidence: SelectedDayPlanResolutionEvidence? = change == "nil" ? nil : .init(
            anchorTimeZoneIdentifier: f.sample.zone.identifier,
            timeZoneDatabaseVersion: change == "foreign" ? f.sample.databaseVersion + "-foreign" : f.sample.databaseVersion)
        let plan = SelectedDayPlan(date: f.plan.date, revision: f.plan.revision, blocks: [block], resolutionEvidence: evidence)
        let startsAt = try SelectedDayPlanTime.instant(on: plan.date, minute: block.startMinute, in: f.sample.zone)
        let endsAt = try SelectedDayPlanTime.instant(on: plan.date, minute: block.endMinute, in: f.sample.zone)
        let alteredRow = M3PlannedOccurrence(occurrenceID: row.occurrenceID, dateKey: row.dateKey, planRevision: row.planRevision,
            kind: row.kind, startsAt: change == "UTC" ? startsAt.addingTimeInterval(60) : startsAt,
            endsAt: endsAt, anchorTimeZoneIdentifier: row.anchorTimeZoneIdentifier)
        let invalid = M3DataSnapshot(plannedOccurrences: [alteredRow], actualIntervals: [], runtime: before.runtime,
            quarantine: [], planDocuments: [.init(dateKey: plan.date.storageKey, payload: try JSONEncoder().encode(plan))],
            deviceIdentities: before.deviceIdentities)
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(invalid) }
        #expect(throws: (any Error).self) { try f.repository.install(invalid) }
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try f.planService.load(for: plan.date) == f.plan)
    }

    @Test("short-civil native facts restore only through exact current opaque Undo")
    func foldUndo() throws {
        let f = try M3B04DSTLabSession(scenario: .shortFoldTwo)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        try f.save()
        let original = f.plan, block = try #require(original.blocks.first), row = try #require(f.snapshot.plannedOccurrences.first)
        let workday = try f.planService.workday(for: original.date)
        let deletion = try f.planService.delete(block, for: original.date, expectedRevision: original.revision, within: workday)
        let deleted = try f.repository.loadSnapshot()
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try f.planService.save(blocks: [block], for: original.date, expectedRevision: deletion.plan.revision, within: workday)
        }
        let start = row.startsAt
        let elapsed = PlanCommandService(store: M3SelectedDayPlanStore(repository: f.repository, timeZone: f.sample.zone),
            workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(configurationStore: M3GentleLoopConfigurationStore(repository: f.repository)),
            editPolicy: .unstarted(now: { start }, timeZoneIdentifier: f.sample.zone.identifier))
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try elapsed.restore(deletion.receipt, expectedRevision: deletion.plan.revision, within: workday)
        }
        #expect(try f.repository.loadSnapshot() == deleted)
        let restored = try f.planService.restore(deletion.receipt, expectedRevision: deletion.plan.revision, within: workday)
        #expect(restored.blocks == original.blocks && restored.resolutionEvidence == original.resolutionEvidence)
        let after = try f.repository.loadSnapshot(), restoredRow = try #require(after.plannedOccurrences.first)
        #expect(after.plannedOccurrences.count == 1)
        #expect(restoredRow.occurrenceID == row.occurrenceID && restoredRow.startsAt == row.startsAt && restoredRow.endsAt == row.endsAt)
        #expect(throws: PlanCommandServiceError.staleRevision(expected: deletion.plan.revision, actual: restored.revision)) {
            try f.planService.restore(deletion.receipt, expectedRevision: deletion.plan.revision, within: workday)
        }
        #expect(try f.repository.loadSnapshot() == after)
    }

    @Test("context-free proposal and File routes refuse new short-civil support without writes; old envelopes stay readable")
    func legacyRoutes() throws {
        let f = try M3B04DSTLabSession(scenario: .shortFoldTwo)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        try f.save()
        let before = f.snapshot, old = try #require(f.plan.blocks.first)
        let store = M3PlanProposalStore(repository: f.repository)
        let proposal = PlanProposalService(planService: f.planService, proposalStore: store)
        let edited = SelectedDayPlanBlock(id: old.id, kind: old.kind, startMinute: old.startMinute, endMinute: old.endMinute, note: "Proposal title")
        #expect(throws: PlanProposalServiceError.invalidPlan(.durationBelowMinimum(old.id))) {
            try proposal.propose(.init(date: f.plan.date, operation: .edit, block: edited))
        }
        let file = FileSelectedDayPlanStore(rootURL: f.rootURL.appending(path: "legacy-plans"))
        #expect(throws: SelectedDayPlanStoreError.invalidPlan(.durationBelowMinimum(old.id))) {
            try file.replace(f.plan, expectedRevision: 0)
        }
        #expect(!FileManager.default.fileExists(atPath: file.rootURL.path))
        #expect(try f.repository.loadSnapshot() == before)

        let legacy = try M3B04DSTLabSession(scenario: .spanningFold)
        defer { try? legacy.close(); try? FileManager.default.removeItem(at: legacy.rootURL) }
        let oldStore = M3PlanProposalStore(repository: legacy.repository)
        let oldService = PlanProposalService(planService: legacy.planService, proposalStore: oldStore)
        let ordinary = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 600, endMinute: 603, note: "Existing semantics")
        let receipt = try oldService.propose(.init(date: legacy.sample.date, operation: .create, block: ordinary))
        let id = try #require(receipt.id), bytes = try #require(try oldStore.load(id: id))
        #expect(try PlanProposalService.inspectStoredEnvelope(from: bytes, expectedID: id) == bytes)
        try M3RetentionSupportedAuthority.validateProposal(bytes, id: id)
        let short = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 700, endMinute: 702, note: "Not satisfied")
        let envelopeBefore = try legacy.repository.loadSnapshot()
        #expect(throws: PlanProposalServiceError.invalidPlan(.durationBelowMinimum(short.id))) {
            try oldService.propose(.init(date: legacy.sample.date, operation: .create, block: short))
        }
        #expect(try legacy.repository.loadSnapshot() == envelopeBefore)
        #expect(try oldStore.load(id: id) == bytes)
        #expect(try legacy.planService.load(for: legacy.sample.date).blocks.isEmpty)
    }

    private func day(_ f: M3B04DSTLabSession, plan: SelectedDayPlan, workday: SelectedDayPlanWorkday) throws -> CurrentWeekScheduleState.Day {
        .init(date: try SelectedDayPlanTime.instant(on: plan.date, minute: 720, in: f.sample.zone),
              plan: plan, workday: workday, isToday: false)
    }

}
#endif
