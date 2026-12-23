#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("B04 contextual Current Status titles", .serialized)
@MainActor
struct M3B04CurrentStatusTests {
    @Test("real saved short folds supply current and Coming Next titles without changing identities or bytes",
          arguments: ["America/New_York", "Australia/Lord_Howe"], [1, 2])
    func savedFoldTitles(zone: String, civilMinutes: Int) throws {
        let f = try Fixture(zone: zone, civilMinutes: civilMinutes); defer { f.close() }
        let current = f.actual(.focus, bound: f.row, start: f.row.startsAt.addingTimeInterval(-60))
        let baseline = f.baseline(until: current.startedAt)
        let snapshot = f.view(current, history: [baseline])
        let now = f.row.startsAt.addingTimeInterval(-30), presentationID = UUID()
        try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
        let value = try f.project(snapshot, at: now, presentationID: presentationID)
        #expect(value.title == f.block.note)
        #expect(value.current == current && value.next == nil)
        #expect(value.deadline == f.row.endsAt)
        #expect(value.token == .init(presentationID: presentationID, executionID: current.executionID, pending: nil))
        #expect(value.actions.map(\.intent) == [.restNow])
        #expect(value.actions.allSatisfy { $0.token == value.token })
        #expect(value.presentation(at: f.row.startsAt).kind == .focus && value.token.executionID == current.executionID)

        let idle = f.actual(.idle)
        let waiting = f.view(idle)
        try CoreDataM3DataRepository.validateHistorySnapshot(waiting)
        let next = try f.project(waiting, at: now)
        #expect(next.current == idle && next.title == "Idle")
        #expect(next.next == .init(occurrenceID: f.row.occurrenceID, kind: f.row.kind, title: f.block.note,
            startsAt: f.row.startsAt, endsAt: f.row.endsAt, isPending: false))
        #expect(next.refreshAt == f.row.startsAt && next.deadline == nil)
        #expect(next.actions.map(\.intent) == [.focusNow, .restNow])
        #expect(next.presentation(at: f.row.startsAt).actions.isEmpty)
        #expect(next.presentation(at: f.row.startsAt).awaitsRecordedTransition)
        #expect(next.current?.executionID == idle.executionID)
        let noDocument = replacing(waiting, rows: f.source.plannedOccurrences, documents: [], runtime: waiting.runtime)
        let fallback = try f.project(noDocument, at: now)
        #expect(fallback.next?.title == "Focus" && fallback.next?.occurrenceID == f.row.occurrenceID)
        #expect(fallback.current == idle)
        print("B04 Current Status: \(zone) civil\(civilMinutes)m elapsed\(f.row.endsAt.timeIntervalSince(f.row.startsAt))s current/next titles, early binding and exact token/UTC preserved; input/store bytes unchanged")
    }

    @Test("Pending and outcome reuse the authenticated short-fold document while Focus keeps its own title")
    func pendingAndOutcome() throws {
        let session = try M3B04DSTLabSession(scenario: .shortFoldTwo)
        let editor = try #require(session.editor)
        editor.draft.kind = .rest; editor.draft.title = "Fold Rest"
        try session.save()
        let focus = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: session.sample.upperMinute - 20,
            endMinute: session.sample.upperMinute - 1, note: "Pre-fold Focus")
        try session.planService.save(blocks: [focus] + session.plan.blocks, for: session.plan.date,
            expectedRevision: session.plan.revision, within: session.planService.workday(for: session.plan.date))
        let f = try Fixture(session: session); defer { f.close() }
        let focusRow = try #require(f.source.plannedOccurrences.first { $0.occurrenceID == focus.id })
        let current = f.actual(.focus, bound: focusRow, start: focusRow.startsAt)
        let now = f.row.startsAt.addingTimeInterval(30)
        let details = M3AskFirstPendingDetails(topology: .asymmetric, targetKind: .rest, planRevision: f.row.planRevision,
            occurrenceStartsAt: f.row.startsAt, occurrenceEndsAt: f.row.endsAt, initialBoundary: f.row.startsAt,
            retryDelay: .oneMinute, continuingFocusExecutionID: current.executionID)
        let pending = M3PendingPayload(generationID: UUID(), occurrenceID: f.row.occurrenceID, status: .awaitingDecision,
            revision: 1, createdAt: f.row.startsAt, updatedAt: f.row.startsAt, askFirst: details)
        try pending.validate()
        let event = try f.event(pending, kind: M3PendingPayload.eventKind, at: pending.updatedAt)
        let snapshot = f.view(current, history: [f.baseline(until: current.startedAt)], events: [event])
        let value = try f.project(snapshot, at: now)
        #expect(value.title == "Pre-fold Focus" && value.current == current)
        #expect(value.next?.title == "Fold Rest" && value.next?.occurrenceID == f.row.occurrenceID)
        #expect(value.next?.isPending == true && value.deadline == nil)
        #expect(value.token.pending == .init(generationID: pending.generationID, occurrenceID: pending.occurrenceID, revision: 1))
        #expect(value.actions.map(\.label) == ["Start Rest", "Skip Rest", "Hide for now"])
        #expect(value.actions.allSatisfy { $0.token == value.token })

        let closed = M3PendingPayload(generationID: pending.generationID, occurrenceID: pending.occurrenceID,
            status: .closed, revision: 2, createdAt: pending.createdAt, updatedAt: now, askFirst: details)
        let outcome = M3AskFirstOutcomeEvent(generationID: pending.generationID, occurrenceID: pending.occurrenceID,
            kind: .skipped, initialBoundary: f.row.startsAt, resolvedAt: now, continuingFocusExecutionID: current.executionID)
        try closed.validate(); try outcome.validate()
        let ended = f.view(current, history: [f.baseline(until: current.startedAt)], events: [event,
            try f.event(closed, kind: M3PendingPayload.eventKind, at: now),
            try f.event(outcome, kind: M3AskFirstOutcomeEvent.eventKind, at: now)])
        let skipped = try f.project(ended, at: now)
        #expect(skipped.current == current && skipped.title == "Pre-fold Focus")
        #expect(skipped.outcome == "Fold Rest skipped." && skipped.pending == nil)
        #expect(skipped.next == nil && skipped.deadline == nil)
        #expect(skipped.token.pending == nil && skipped.actions.map(\.intent) == [.restNow])
        #expect(skipped.explanation.contains("Focus continues after a skipped Rest"))
        // Events/Actual are deterministic reader inputs; the plan was really
        // saved. This does not claim an arbitrary fold runtime producer exists.
        print("B04 Current Status: saved fold Rest Pending/outcome keep separate Focus/Rest titles and immutable action identities; input/store bytes unchanged")
    }

    @Test("short-fold titles fail closed for missing/foreign evidence, exact row and configuration mismatches",
          arguments: ["nil", "foreign", "ordinary", "UTC", "revision", "kind", "extra", "configuration", "anchor", "workday", "calendar", "runtime", "date", "duplicate", "extreme"])
    func invalidContext(change: String) throws {
        let f = try Fixture(); defer { f.close() }
        var plan = f.plan
        let block = SelectedDayPlanBlock(id: f.block.id, kind: f.block.kind,
            startMinute: change == "extreme" ? .min : change == "ordinary" ? 600 : f.block.startMinute,
            endMinute: change == "extreme" ? .max : change == "ordinary" ? 602 : f.block.endMinute, note: f.block.note)
        let evidence: SelectedDayPlanResolutionEvidence? = change == "nil" ? nil : .init(
            anchorTimeZoneIdentifier: f.session.sample.zone.identifier,
            timeZoneDatabaseVersion: change == "foreign" ? f.session.sample.databaseVersion + "-foreign" : f.session.sample.databaseVersion)
        plan = try .init(date: change == "date" ? WorkdayCalendar.day(after: f.plan.date) : f.plan.date,
                     revision: f.plan.revision, blocks: [block], resolutionEvidence: evidence)
        let startsAt = change == "ordinary" ? try SelectedDayPlanTime.instant(on: f.plan.date, minute: 600, in: f.session.sample.zone) : f.row.startsAt
        let endsAt = change == "ordinary" ? try SelectedDayPlanTime.instant(on: f.plan.date, minute: 602, in: f.session.sample.zone) : f.row.endsAt
        let row = M3PlannedOccurrence(occurrenceID: f.row.occurrenceID, dateKey: f.row.dateKey,
            planRevision: change == "revision" ? f.row.planRevision + 1 : f.row.planRevision,
            kind: change == "kind" ? .rest : f.row.kind, startsAt: change == "UTC" ? startsAt.addingTimeInterval(60) : startsAt,
            endsAt: endsAt, anchorTimeZoneIdentifier: f.row.anchorTimeZoneIdentifier)
        var rows = [row]
        if change == "extra" {
            rows.append(.init(occurrenceID: UUID(), dateKey: row.dateKey, planRevision: row.planRevision, kind: .rest,
                startsAt: endsAt.addingTimeInterval(60), endsAt: endsAt.addingTimeInterval(240),
                anchorTimeZoneIdentifier: row.anchorTimeZoneIdentifier))
        }
        let document = M3PlanDocument(dateKey: f.row.dateKey, payload: try JSONEncoder().encode(plan))
        var configuration = f.configuration
        if change == "anchor" {
            configuration.workdayCalendar = .init(anchorTimeZoneIdentifier: "Europe/London", baselineRules: configuration.workdayRules)
        } else if change == "calendar" { configuration.workdayCalendar = nil }
        else if change == "workday" {
            let rules = configuration.workdayRules.map { rule in
                WorkdayRule(id: rule.id, revision: rule.revision, weekday: rule.weekday, enabled: true,
                    localStartTime: .init(hour: 10, minute: 0), localEndTime: .init(hour: 0, minute: 0))
            }
            configuration.workdayCalendar = .init(anchorTimeZoneIdentifier: f.session.sample.zone.identifier, baselineRules: rules)
        }
        try configuration.validate()
        let idle = f.actual(.idle), source = f.view(change == "runtime" ? nil : idle)
        let runtime: M3RuntimeState? = change == "runtime" ? nil : .init(deviceID: f.runtime.deviceID,
            configuration: change == "configuration" ? Data("{}".utf8) : try JSONEncoder().encode(configuration),
            session: nil, onboarding: f.runtime.onboarding, activeExecutionID: idle.executionID)
        let malformed = replacing(source, rows: rows, documents: change == "duplicate" ? [document, document] : [document], runtime: runtime)
        let now = change == "runtime" ? f.workday.startsAt.addingTimeInterval(-30) : startsAt.addingTimeInterval(-30)
        #expect(throws: M3TodayCurrentStatusError.invalidTitle) { try f.project(malformed, at: now) }
        print("B04 Current Status: rejected \(change) title context after valid timeline/Actual coverage; input/store bytes unchanged")
    }

    @Test("supported legacy spring120s titles and absent-document kind fallback retain their previous behavior",
          arguments: [false, true])
    func legacyAndFallback(evidenced: Bool) throws {
        let session = try M3B04DSTLabSession(scenario: .spanningGap)
        let block = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: session.sample.lowerMinute - 1,
            endMinute: session.sample.upperMinute + 1, note: "  Saved Spring Fact  ")
        let plan = SelectedDayPlan(date: session.sample.date, revision: 1, blocks: [block], resolutionEvidence: evidenced ? .init(
            anchorTimeZoneIdentifier: session.sample.zone.identifier, timeZoneDatabaseVersion: session.sample.databaseVersion) : nil)
        try plan.validate()
        let row = M3PlannedOccurrence(occurrenceID: block.id, dateKey: plan.date.storageKey, planRevision: 1, kind: .focus,
            startsAt: try SelectedDayPlanTime.instant(on: plan.date, minute: block.startMinute, in: session.sample.zone),
            endsAt: try SelectedDayPlanTime.instant(on: plan.date, minute: block.endMinute, in: session.sample.zone),
            anchorTimeZoneIdentifier: session.sample.zone.identifier)
        #expect(row.endsAt.timeIntervalSince(row.startsAt) == 120)
        try session.repository.install(.init(plannedOccurrences: [row], actualIntervals: [], runtime: session.snapshot.runtime,
            quarantine: [], planDocuments: [.init(dateKey: plan.date.storageKey, payload: try JSONEncoder().encode(plan))],
            deviceIdentities: session.snapshot.deviceIdentities))
        let f = try Fixture(session: session); defer { f.close() }
        let current = f.actual(.focus, bound: row, start: row.startsAt.addingTimeInterval(-60))
        let bound = f.view(current, history: [f.baseline(until: current.startedAt)])
        try CoreDataM3DataRepository.validateHistorySnapshot(bound)
        #expect(try f.project(bound, at: row.startsAt.addingTimeInterval(-30)).title == "Saved Spring Fact")
        let next = try f.project(f.view(f.actual(.idle)), at: row.startsAt.addingTimeInterval(-30))
        #expect(next.next?.title == "Saved Spring Fact")
        let noDocument = replacing(bound, rows: f.source.plannedOccurrences, documents: [], runtime: bound.runtime)
        #expect(try f.project(noDocument, at: row.startsAt.addingTimeInterval(-30)).title == "Focus")
        print("B04 Current Status: supported legacy spring120s \(evidenced ? "current" : "nil") evidence keeps title; absent document keeps kind fallback; input/store bytes unchanged")
    }

    private func replacing(_ source: M3DataSnapshot, rows: [M3PlannedOccurrence], documents: [M3PlanDocument], runtime: M3RuntimeState?) -> M3DataSnapshot {
        .init(plannedOccurrences: rows, actualIntervals: source.actualIntervals, runtime: runtime, quarantine: source.quarantine,
            planDocuments: documents, reminderDocuments: source.reminderDocuments, actionReceipts: source.actionReceipts,
            lifecycleIntervals: source.lifecycleIntervals, actionEvents: source.actionEvents, deviceIdentities: source.deviceIdentities,
            retentionState: source.retentionState, planProposals: source.planProposals)
    }

    @MainActor
    private struct Fixture {
        let session: M3B04DSTLabSession
        let source: M3DataSnapshot
        let runtime: M3RuntimeState
        let configuration: GentleLoopConfiguration
        let plan: SelectedDayPlan
        let block: SelectedDayPlanBlock
        let row: M3PlannedOccurrence
        let workday: M3WorkdaySnapshot
        let day: M3TodayTimelineDay
        init(zone: String = "America/New_York", civilMinutes: Int = 2) throws {
            let session = try M3B04DSTLabSession(scenario: civilMinutes == 1 ? .shortFoldOne : .shortFoldTwo, zoneIdentifier: zone)
            try session.save()
            try self.init(session: session)
        }
        init(session: M3B04DSTLabSession) throws {
            self.session = session
            source = try session.repository.loadSnapshot()
            runtime = try #require(source.runtime)
            configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
            let document = try #require(source.planDocuments.first)
            plan = try JSONDecoder().decode(SelectedDayPlan.self, from: document.payload)
            block = try #require(plan.blocks.first { $0.endMinute - $0.startMinute < 3 } ?? plan.blocks.first)
            let blockID = block.id
            row = try #require(source.plannedOccurrences.first { $0.occurrenceID == blockID })
            let window = try #require(try configuration.workWindow(on: plan.date, fallbackTimeZone: session.sample.zone))
            workday = .init(ruleID: window.ruleID, ruleRevision: window.ruleRevision, localDayKey: window.localDayKey,
                startsAt: window.startAt, endsAt: window.endAt, timeZoneIdentifier: window.timeZoneIdentifier)
            day = try .init(dateKey: row.dateKey, timeZoneIdentifier: session.sample.zone.identifier, workday: workday)
        }
        func actual(_ kind: M3ActualKind, bound row: M3PlannedOccurrence? = nil, start: Date? = nil) -> M3ActualInterval {
            .init(executionID: UUID(), kind: kind, startedAt: start ?? workday.startsAt, endedAt: nil,
                plannedOccurrenceID: row?.occurrenceID, reasonCode: "b04.test.synthetic.current", workdaySnapshot: workday)
        }
        func baseline(until end: Date) -> M3ActualInterval {
            .init(executionID: UUID(), kind: .idle, startedAt: workday.startsAt, endedAt: end,
                plannedOccurrenceID: nil, reasonCode: "b04.test.synthetic.coverage", workdaySnapshot: workday)
        }
        func view(_ current: M3ActualInterval?, history: [M3ActualInterval] = [], events: [M3ActionEvent] = []) -> M3DataSnapshot {
            .init(plannedOccurrences: source.plannedOccurrences, actualIntervals: history + (current.map { [$0] } ?? []),
                runtime: .init(deviceID: runtime.deviceID, configuration: runtime.configuration, session: nil,
                    onboarding: runtime.onboarding, activeExecutionID: current?.executionID, sessionRevision: runtime.sessionRevision),
                quarantine: source.quarantine, planDocuments: source.planDocuments, actionEvents: events,
                deviceIdentities: source.deviceIdentities)
        }
        func event<T: Encodable>(_ value: T, kind: String, at date: Date) throws -> M3ActionEvent {
            .init(eventID: UUID(), idempotencyKey: UUID(), occurredAt: date, kind: kind, payload: try JSONEncoder().encode(value))
        }
        func project(_ snapshot: M3DataSnapshot, at now: Date, presentationID: UUID = UUID()) throws -> M3TodayCurrentStatus {
            // Establish valid timeline and full Actual coverage independently;
            // malformed title inputs must fail at the title boundary itself.
            _ = try M3TodayTimelineProjector.project(snapshot: snapshot, day: day, observedAt: now)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let bytes = try encoder.encode(snapshot), storeBytes = try encoder.encode(source)
            defer {
                #expect((try? encoder.encode(snapshot)) == bytes)
                #expect((try? session.repository.loadSnapshot()).flatMap { try? encoder.encode($0) } == storeBytes)
            }
            return try M3TodayCurrentStatusProjector.project(snapshot: snapshot, day: day,
                observedAt: now, presentationID: presentationID)
        }
        func close() { try? session.close(); try? FileManager.default.removeItem(at: session.rootURL) }
    }
}
#endif
