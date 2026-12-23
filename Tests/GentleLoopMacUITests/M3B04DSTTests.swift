#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("B04 production authoring and Inspector", .serialized)
@MainActor
struct M3B04DSTTests {
    @Test("gap create/edit retains draft and refuses both UI and direct service with no write",
          arguments: [M3B04DSTLabSample.Scenario.gapStart, .gapEnd], [false, true])
    func gapRefusal(scenario: M3B04DSTLabSample.Scenario, editing: Bool) throws {
        let f = try M3B04DSTLabSession(scenario: scenario)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        if editing {
            let first = try #require(f.editor)
            first.draft.start = .init(minute: f.sample.lowerMinute - 30)
            first.draft.end = .init(minute: f.sample.lowerMinute - 10)
            try f.save()
            try f.editSavedBlock()
            let editor = try #require(f.editor)
            let minutes = f.sample.minutes(for: scenario)
            editor.draft.start = .init(minute: minutes.start)
            editor.draft.end = .init(minute: minutes.end)
        }
        let editor = try #require(f.editor)
        let draft = editor.draft
        let before = try f.repository.loadSnapshot()
        #expect(editor.validationMessage?.contains("DST Gap") == true)
        #expect(editor.validationMessage?.contains(scenario == .gapStart ? "Start" : "End") == true)
        #expect(editor.validationMessage?.contains(f.sample.zone.identifier) == true)
        #expect(!editor.canSave)
        #expect(editor.duration == nil)
        try f.verifyRejectedDraft()
        #expect(editor.draft == draft)
        #expect(try f.repository.loadSnapshot() == before)
        let block = SelectedDayPlanBlock(id: draft.id, kind: .focus, startMinute: draft.start.minute!, endMinute: draft.endMinute!, note: draft.title)
        #expect(throws: SelectedDayPlanTime.ResolutionError.nonexistentTime) {
            try f.planService.save(blocks: [block], for: f.sample.date, expectedRevision: f.plan.revision,
                                   within: f.planService.workday(for: f.sample.date))
        }
        #expect(try f.repository.loadSnapshot() == before)
        editor.draft.start = .init(minute: f.sample.midpoint)
        editor.draft.end = .init(minute: f.sample.midpoint + 1)
        #expect(editor.validationMessage?.contains("DST Gap") == true, "A recognized gap must not be hidden by a secondary minimum-duration error")
        #expect(!editor.canSave)
        editor.draft.start.text = "not a time"
        #expect(editor.validationMessage == "Enter a valid time for Start and End.")
        #expect(!editor.canSave)
    }

    @Test("fold first-only row survives same-store reopen and repeated no-op saves",
          arguments: [M3B04DSTLabSample.Scenario.foldStart, .foldEnd], ["America/New_York", "Australia/Lord_Howe"])
    func foldIdentity(scenario: M3B04DSTLabSample.Scenario, zone: String) throws {
        let f = try M3B04DSTLabSession(scenario: scenario, zoneIdentifier: zone)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        let editor = try #require(f.editor)
        let id = editor.draft.id
        #expect(editor.canSave)
        #expect(editor.timeZoneContext.contains("first occurrence"))
        #expect(editor.timeZoneContext.contains(zone))
        #expect(editor.timeZoneContext.contains("UTC"))
        try f.save()
        let row = try #require(f.snapshot.plannedOccurrences.first)
        let selected = scenario == .foldStart ? row.startsAt : row.endsAt
        #expect(selected == f.sample.midpointCandidates[0])
        #expect(selected != f.sample.midpointCandidates[1])
        #expect(row.occurrenceID == id)
        #expect(f.snapshot.plannedOccurrences.count == 1)
        #expect(f.plan.resolutionEvidence?.version == 1)
        #expect(f.plan.resolutionEvidence?.timeZoneDatabaseVersion == TimeZone.timeZoneDataVersion)
        #expect(f.plan.resolutionEvidence?.anchorTimeZoneIdentifier == zone)
        let saved = f.snapshot
        #expect(!editor.save(), "A duplicate stale Inspector request cannot add a second identity")
        #expect(try f.repository.loadSnapshot() == saved)
        for _ in 0..<2 { try f.reopenAndVerify(); #expect(f.snapshot == saved) }
        try f.editSavedBlock()
        #expect(f.editor?.draft.id == id)
        try f.save()
        #expect(f.snapshot == saved)
    }

    @Test("spanning duration matches generated occurrence and real Today readers",
          arguments: [M3B04DSTLabSample.Scenario.spanningGap, .spanningFold], ["America/New_York", "Australia/Lord_Howe"])
    func elapsed(scenario: M3B04DSTLabSample.Scenario, zone: String) throws {
        let f = try M3B04DSTLabSession(scenario: scenario, zoneIdentifier: zone)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        let editor = try #require(f.editor)
        let wallMinutes = editor.draft.endMinute! - editor.draft.start.minute!
        let elapsed = wallMinutes * 60 - (f.sample.afterOffset - f.sample.beforeOffset)
        #expect(editor.canSave)
        #expect(editor.duration == elapsed / 60)
        #expect(editor.duration != wallMinutes)
        try f.save()
        let row = try #require(f.snapshot.plannedOccurrences.first)
        let segment = try #require(f.timeline?.planned.first)
        #expect(row.endsAt.timeIntervalSince(row.startsAt) == Double(elapsed))
        #expect(segment.start == row.startsAt && segment.end == row.endsAt)
        #expect(segment.recordID == row.occurrenceID)
        #expect(f.goals?.plannedFocusSeconds == Double(elapsed))
        #expect(f.snapshot.actualIntervals.isEmpty)
        #expect(f.snapshot.actionEvents.isEmpty)
    }

    @Test("elapsed below three minutes refuses Inspector and new/retimed service authoring")
    func shortElapsed() throws {
        let f = try M3B04DSTLabSession(scenario: .spanningGap)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        let editor = try #require(f.editor)
        editor.draft.start = .init(minute: f.sample.lowerMinute - 1)
        editor.draft.end = .init(minute: f.sample.upperMinute + 1)
        #expect(editor.duration == 2)
        #expect(editor.validationMessage?.contains("3 minutes of elapsed") == true)
        #expect(!editor.canSave)
        let short = SelectedDayPlanBlock(id: editor.draft.id, kind: .focus,
            startMinute: editor.draft.start.minute!, endMinute: editor.draft.endMinute!, note: "Short elapsed")
        let before = try f.repository.loadSnapshot()
        #expect(throws: PlanCommandServiceError.invalidPlan(.durationBelowMinimum(short.id))) {
            try f.planService.save(blocks: [short], for: f.sample.date, expectedRevision: 0,
                                  within: f.planService.workday(for: f.sample.date))
        }
        #expect(try f.repository.loadSnapshot() == before)
        editor.draft.start = .init(minute: f.sample.lowerMinute - 2)
        #expect(editor.duration == 3)
        #expect(editor.canSave)
        try f.save()
        let saved = f.snapshot
        #expect(throws: PlanCommandServiceError.invalidPlan(.durationBelowMinimum(short.id))) {
            try f.planService.save(blocks: [short], for: f.sample.date, expectedRevision: f.plan.revision,
                                  within: f.planService.workday(for: f.sample.date))
        }
        #expect(try f.repository.loadSnapshot() == saved)
    }

    @Test("existing short-elapsed facts permit reload, no-op and note-only edit without re-resolution changes")
    func retainedShortFacts() throws {
        let f = try M3B04DSTLabSession(scenario: .spanningGap)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        let block = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: f.sample.lowerMinute - 1,
                                        endMinute: f.sample.upperMinute + 1, note: "Previously saved")
        let plan = SelectedDayPlan(date: f.sample.date, revision: 1, blocks: [block],
            resolutionEvidence: .init(anchorTimeZoneIdentifier: f.sample.zone.identifier, timeZoneDatabaseVersion: TimeZone.timeZoneDataVersion))
        let row = M3PlannedOccurrence(occurrenceID: block.id, dateKey: plan.date.storageKey, planRevision: plan.revision, kind: .focus,
            startsAt: try SelectedDayPlanTime.instant(on: plan.date, minute: block.startMinute, in: f.sample.zone),
            endsAt: try SelectedDayPlanTime.instant(on: plan.date, minute: block.endMinute, in: f.sample.zone),
            anchorTimeZoneIdentifier: f.sample.zone.identifier)
        // Model an already persisted valid B01 document through the existing
        // installer, without weakening its reader or touching a real store.
        try f.repository.install(.init(plannedOccurrences: [row], actualIntervals: [], runtime: f.snapshot.runtime, quarantine: [],
            planDocuments: [.init(dateKey: plan.date.storageKey, payload: try JSONEncoder().encode(plan))],
            deviceIdentities: f.snapshot.deviceIdentities))
        let before = try f.repository.loadSnapshot()
        #expect(try f.planService.load(for: plan.date) == plan)
        #expect(try f.planService.save(blocks: plan.blocks, for: plan.date, expectedRevision: plan.revision,
                                      within: f.planService.workday(for: plan.date)) == plan)
        #expect(try f.repository.loadSnapshot() == before)
        let reopened = try CoreDataM3DataRepository.open(storeURL: f.storeURL)
        defer { try? reopened.shutdown() }
        #expect(try reopened.loadSnapshot() == before)
        let editor = ScheduleBlockInspector(service: f.planService, plan: plan, workday: try f.planService.workday(for: plan.date),
            timeZone: f.sample.zone, now: f.sample.now,
            draft: .init(id: block.id, title: block.note, kind: block.kind, start: .init(minute: block.startMinute),
                         end: .init(minute: block.endMinute), endsAtDayBoundary: false), original: block)
        #expect(editor.duration == 2 && editor.canSave)
        editor.draft.title = "Note only"
        #expect(editor.save())
        let edited = try f.repository.loadSnapshot()
        let updatedRow = try #require(edited.plannedOccurrences.first)
        #expect(updatedRow.startsAt == row.startsAt && updatedRow.endsAt == row.endsAt && updatedRow.occurrenceID == row.occurrenceID)
        #expect(edited.plannedOccurrences.count == 1)
        #expect(try f.planService.load(for: plan.date).resolutionEvidence == plan.resolutionEvidence)
    }

    @Test("End of day stays exclusive and 12 AM remains minute zero")
    func endOfDay() throws {
        let f = try M3B04DSTLabSession(scenario: .spanningFold)
        defer { try? f.close(); try? FileManager.default.removeItem(at: f.rootURL) }
        let editor = try #require(f.editor)
        editor.draft.start = .init(minute: 1_410)
        editor.draft.endsAtDayBoundary = true
        #expect(editor.duration == 30 && editor.canSave)
        try f.save()
        #expect(f.plan.blocks.first?.endMinute == 1_440)
        #expect(f.snapshot.plannedOccurrences.first?.endsAt == f.timeline?.day.end)
        try f.editSavedBlock()
        let reopened = try #require(f.editor)
        reopened.draft.endsAtDayBoundary = false
        reopened.draft.end = .init(minute: 0)
        #expect(reopened.draft.endMinute == 0)
        #expect(reopened.validationMessage == "End must be later than Start.")
        #expect(!reopened.canSave)
    }
}
#endif
