#if DEBUG
// Debug only: the fixture is built on the Debug-only M3AskFirstLabScenario.
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A20 immutable Current Status projection")
struct M3TodayCurrentStatusProjectionTests {
    @Test("All six Actual states keep raw identity and distinct explanations")
    func sixStates() throws {
        let f = try CurrentStatusFixture()
        for kind in [M3ActualKind.focus, .rest, .idle, .away, .unavailable, .unknown] {
            let current = f.actual(kind)
            let value = try f.project(current, at: 1)
            let display = value.presentation(at: f.at(1))
            #expect(value.current == current)
            #expect(display.actualLabel == kind.rawValue.capitalized)
            #expect(!display.explanation.isEmpty)
            #expect(!display.explanation.lowercased().contains("crash"))
            if [.away, .unavailable, .unknown].contains(kind) { #expect(display.actions.isEmpty) }
        }
    }

    @Test("New Focus and Rest are current immediately, regardless of T2's five-second filter")
    func immediateCurrent() throws {
        let f = try CurrentStatusFixture()
        for kind in [M3ActualKind.focus, .rest] {
            let current = f.actual(kind)
            let snapshot = f.snapshot(current)
            let timeline = try M3TodayTimelineProjector.project(snapshot: snapshot, day: f.day, observedAt: f.at(0))
            #expect(timeline.presentation(at: f.at(0)).openSegment == nil)
            let value = try f.project(current, at: 0)
            #expect(value.presentation(at: f.at(0)).kind == kind)
            #expect(value.current?.executionID == current.executionID)
        }
    }

    @Test("Ordinary actions omit same-state and scheduled End; temporary End requires unbound manual provenance")
    func ordinaryActions() throws {
        let f = try CurrentStatusFixture()
        let focus = try f.project(f.actual(.focus, occurrenceID: M3AskFirstLabScenario.focusA), at: 1)
        #expect(focus.actions.map(\.intent) == [.restNow])
        let rest = try f.project(f.actual(.rest, occurrenceID: M3AskFirstLabScenario.restB), at: 1)
        #expect(rest.actions.map(\.intent) == [.focusNow])
        let idle = try f.project(f.actual(.idle), at: 1)
        #expect(idle.actions.map(\.intent) == [.focusNow, .restNow])
        for kind in [M3ActualKind.focus, .rest] {
            let temporary = try f.project(f.actual(kind), at: 1)
            #expect(temporary.actions.contains { $0.intent == .endTemporary })
            #expect(temporary.presentation(at: f.at(1)).isTemporary)
        }
        let routine = M3ActualInterval(executionID: UUID(), kind: .focus, startedAt: f.at(0), endedAt: nil,
            plannedOccurrenceID: nil, provenanceKind: .routine, workdaySnapshot: f.workday)
        #expect(try !f.project(routine, at: 1).actions.contains { $0.intent == .endTemporary })
    }

    @Test("A display tick enables a positive-duration transition without a data read")
    func transitionRequiresPositiveDuration() throws {
        let f = try CurrentStatusFixture()
        let current = f.actual(.focus)
        let status = try f.project(current, at: 0)
        #expect(status.presentation(at: f.at(0)).actions.isEmpty)
        #expect(status.presentation(at: f.at(1)).actions.map(\.intent) == [.restNow, .endTemporary])
        let idle = f.actual(.idle)
        let pending = try f.project(idle, at: 0,
            pending: f.pending(for: M3AskFirstLabScenario.focusA, current: idle))
        #expect(pending.presentation(at: f.at(0)).actions.map(\.intent) == [.skipPending, .hidePending])
        #expect(pending.presentation(at: f.at(1)).actions.first?.intent == .startPending)
    }

    @Test("Focus Pending retains current's own title and next's own identity even with reordered records")
    func pendingTitles() throws {
        let f = try CurrentStatusFixture()
        let focus = f.actual(.focus, occurrenceID: M3AskFirstLabScenario.focusA)
        let pending = f.pending(for: M3AskFirstLabScenario.restB, current: focus)
        let value = try f.project(focus, at: 1201, pending: pending, reversePlans: true)
        #expect(value.title == "Focus A")
        #expect(value.next?.title == "Rest B")
        #expect(value.next?.occurrenceID == M3AskFirstLabScenario.restB)
        #expect(value.current?.executionID == focus.executionID)
        #expect(value.actions.map(\.label) == ["Start Rest", "Skip Rest", "Hide for now"])
        #expect(value.actions.allSatisfy { $0.token == value.token })
        #expect(value.deadline == nil)
        #expect(value.presentation(at: f.at(1201)).kind == .focus)
    }

    @Test("Idle Pending can target Focus or Rest without becoming another Actual state")
    func idlePending() throws {
        let f = try CurrentStatusFixture()
        let idle = f.actual(.idle)
        for (id, time, kind) in [(M3AskFirstLabScenario.focusA, 1.0, "Focus"),
                                 (M3AskFirstLabScenario.restB, 1201.0, "Rest")] {
            let value = try f.project(idle, at: time, pending: f.pending(for: id, current: idle))
            #expect(value.presentation(at: f.at(time)).kind == .idle)
            #expect(value.actions.map(\.label) == ["Start \(kind)", "Skip \(kind)", "Hide for now"])
        }
    }

    @Test("Hidden prompts retain read-only Coming Next but never acquire generic controls or reappear on a tick")
    func hiddenPrompts() throws {
        let f = try CurrentStatusFixture()
        let focus = f.actual(.focus, occurrenceID: M3AskFirstLabScenario.focusA)
        for prompt in [M3AskFirstPromptState.hiddenUntilFinalRetry, .hiddenAfterFinalRetry] {
            let value = try f.project(focus, at: 1400,
                pending: f.pending(for: M3AskFirstLabScenario.restB, current: focus, prompt: prompt))
            #expect(value.next?.title == "Rest B")
            #expect(value.actions.isEmpty)
            #expect(value.presentation(at: f.at(1450)).actions.isEmpty)
            #expect(value.presentation(at: f.at(1450)).pendingExplanation?.contains("hidden") == true)
        }
    }

    @Test("Expired Rest offer and boundary ticks keep Actual and do not manufacture an outcome")
    func ticksCannotClose() throws {
        let f = try CurrentStatusFixture()
        let focus = f.actual(.focus, occurrenceID: M3AskFirstLabScenario.focusA)
        let value = try f.project(focus, at: 1801,
            pending: f.pending(for: M3AskFirstLabScenario.restB, current: focus))
        let gap = value.presentation(at: f.at(2401))
        #expect(gap.kind == .focus)
        #expect(gap.actions.isEmpty)
        #expect(gap.remainingSeconds == nil)
        #expect(gap.pendingExplanation?.contains("elapsed") == true)
        #expect(gap.outcome == nil)
        let tracking = value.presentation(at: f.workday.endsAt)
        #expect(tracking.kind == .focus)
        #expect(tracking.title == "Focus A")
        #expect(tracking.actions.isEmpty)
        #expect(tracking.explanation.contains("Waiting for a recorded transition"))
        #expect(value.current == focus)
    }

    @Test("Terminal and legacy Pending never expose Start Skip Hide")
    func terminalAndLegacy() throws {
        let f = try CurrentStatusFixture()
        let current = f.actual(.idle)
        for status in [M3PendingPayload.Status.closed, .interruptedByAway, .awaitingDecision] {
            let pending = M3PendingPayload(generationID: UUID(), occurrenceID: M3AskFirstLabScenario.focusA,
                status: status, revision: 0, createdAt: f.at(0), updatedAt: f.at(0))
            let value = try f.project(current, at: 1, pending: pending)
            #expect(!value.actions.contains { [.startPending, .skipPending, .hidePending].contains($0.intent) })
            if status == .awaitingDecision { #expect(value.actions.isEmpty) }
        }
    }

    @Test("Stale pending revision, occurrence and continuing execution fail closed")
    func stalePending() throws {
        let f = try CurrentStatusFixture()
        let current = f.actual(.focus, occurrenceID: M3AskFirstLabScenario.focusA)
        let different = f.actual(.focus, occurrenceID: M3AskFirstLabScenario.focusA)
        #expect(throws: M3TodayCurrentStatusError.invalidPending) {
            try f.project(current, at: 1201,
                pending: f.pending(for: M3AskFirstLabScenario.restB, current: different))
        }
        #expect(throws: M3TodayCurrentStatusError.invalidPending) {
            try f.project(current, at: 1201,
                pending: f.pending(for: M3AskFirstLabScenario.restB, current: current, revision: 999))
        }
    }

    @Test("Informational Coming Next does not infer that a planned Rest is the current Actual")
    func actualNotPlanned() throws {
        let f = try CurrentStatusFixture()
        let idle = try f.project(f.actual(.idle), at: 1201)
        #expect(idle.current?.kind == .idle)
        #expect(idle.next?.occurrenceID == M3AskFirstLabScenario.restC)
        #expect(idle.next?.isPending == false)
    }

    @Test("Idle and pre-schedule clocks wait for authoritative facts at the next boundary")
    func nextBoundaryRevokesActions() throws {
        let f = try CurrentStatusFixture()
        let idle = try f.project(f.actual(.idle), at: 1)
        #expect(!idle.presentation(at: f.at(1199)).actions.isEmpty)
        let boundary = idle.presentation(at: f.at(1200))
        #expect(boundary.kind == .idle)
        #expect(boundary.actions.isEmpty)
        #expect(boundary.awaitsRecordedTransition)
        let before = try f.project(nil, at: -1)
        let started = before.presentation(at: f.at(0))
        #expect(started.kind == nil)
        #expect(started.actualLabel == "Status unavailable")
        #expect(started.title == "Waiting for current status")
        #expect(started.actions.isEmpty)
    }

    @Test("Rest mode identity is metadata and extended deadline uses supplied execution identity")
    func restModeAndDeadline() throws {
        let f = try CurrentStatusFixture()
        let rest = f.actual(.rest, occurrenceID: M3AskFirstLabScenario.restB)
        let deadline = M3TodayCurrentDeadline(executionID: rest.executionID, endsAt: f.at(2100))
        let off = try f.project(rest, at: 1801, deadline: deadline, mode: .offScreen)
        let on = try f.project(rest, at: 1801, deadline: deadline, mode: .onScreen)
        #expect(off.current == on.current)
        #expect(off.presentation(at: f.at(1801)).remainingSeconds == 299)
        #expect(off.presentation(at: f.at(2100)).remainingSeconds == nil)
        #expect(off.actions.last?.intent == .onScreenRest)
        #expect(on.actions.last?.intent == .offScreenRest)
        #expect(throws: M3TodayCurrentStatusError.invalidDeadline) {
            try f.project(rest, at: 1801, deadline: .init(executionID: UUID(), endsAt: f.at(2100)))
        }
    }

    @Test("Outside before, settled after, and non-workday have honest schedule copy and no actions")
    func outsideSchedule() throws {
        let f = try CurrentStatusFixture()
        let before = try f.project(nil, at: -1)
        #expect(before.title == "Your schedule hasn’t started yet")
        #expect(before.actions.isEmpty)
        let closed = M3ActualInterval(executionID: UUID(), kind: .idle, startedAt: f.at(0),
            endedAt: f.workday.endsAt, plannedOccurrenceID: nil, workdaySnapshot: f.workday)
        let after = try M3TodayCurrentStatusProjector.project(snapshot: f.snapshot(nil, history: [closed]),
            day: f.day, observedAt: f.workday.endsAt, presentationID: UUID())
        #expect(after.title == "Today’s schedule is complete")
        #expect(after.next == nil)
        #expect(after.actions.isEmpty)
        #expect(after.presentation(at: f.day.end).title == "Waiting for current status")
        #expect(after.presentation(at: f.day.end).actions.isEmpty)
        let noDay = try M3TodayTimelineDay(dateKey: f.day.dateKey, timeZoneIdentifier: "GMT", workday: nil)
        let none = try M3TodayCurrentStatusProjector.project(
            snapshot: .init(plannedOccurrences: [], actualIntervals: [], runtime: nil, quarantine: []),
            day: noDay, observedAt: f.at(0), presentationID: UUID())
        #expect(none.title == "No schedule today")
        #expect(none.actions.isEmpty)
    }

    @Test("An unresolved bound occurrence fails closed while truly unbound execution stays usable",
          arguments: [M3ActualKind.focus, .rest])
    func unresolvedBoundOccurrence(kind: M3ActualKind) throws {
        let f = try CurrentStatusFixture()
        let broken = f.actual(kind, occurrenceID: UUID())
        #expect(throws: M3TodayCurrentStatusError.inconsistentCurrent) {
            try f.project(broken, at: 1)
        }

        let unbound = f.actual(kind)
        let value = try f.project(unbound, at: 1)
        let display = value.presentation(at: f.at(1))
        #expect(value.current == unbound)
        #expect(display.kind == kind)
        #expect(display.isTemporary)
        #expect(display.actions.contains { $0.intent == .endTemporary })
        #expect(display.actions.contains { $0.intent == (kind == .focus ? .restNow : .focusNow) })
    }

    @Test("Busy caller, clock reversal and missing current identity suppress runtime actions")
    func failuresAndBusy() throws {
        let f = try CurrentStatusFixture()
        let current = f.actual(.focus)
        let busy = try M3TodayCurrentStatusProjector.project(snapshot: f.snapshot(current), day: f.day,
            observedAt: f.at(1), presentationID: UUID(), canCommit: false)
        #expect(busy.actions.isEmpty)
        let ready = try f.project(current, at: 1)
        #expect(ready.presentation(at: f.at(0)).actions.isEmpty)
        let mismatched = M3DataSnapshot(plannedOccurrences: f.seed.plannedOccurrences,
            actualIntervals: [current], runtime: f.seed.runtime, quarantine: [], planDocuments: f.seed.planDocuments)
        #expect(throws: M3TodayCurrentStatusError.inconsistentCurrent) {
            try M3TodayCurrentStatusProjector.project(snapshot: mismatched, day: f.day,
                observedAt: f.at(1), presentationID: UUID())
        }
    }
}

private struct CurrentStatusFixture {
    let seed: M3DataSnapshot
    let workday: M3WorkdaySnapshot
    let day: M3TodayTimelineDay
    init() throws {
        seed = try M3AskFirstLabScenario.make(identity: UUID())
        let window = try M3AskFirstLabScenario.admit(snapshot: seed).coverage
        workday = .init(ruleID: window.ruleID, ruleRevision: window.ruleRevision,
            localDayKey: window.localDayKey, startsAt: window.startAt, endsAt: window.endAt,
            timeZoneIdentifier: window.timeZoneIdentifier)
        day = try .init(dateKey: window.localDayKey, timeZoneIdentifier: window.timeZoneIdentifier, workday: workday)
    }
    func at(_ seconds: TimeInterval) -> Date { workday.startsAt.addingTimeInterval(seconds) }
    func actual(_ kind: M3ActualKind, occurrenceID: UUID? = nil) -> M3ActualInterval {
        .init(executionID: UUID(), kind: kind, startedAt: at(0), endedAt: nil,
            plannedOccurrenceID: occurrenceID, reasonCode: "synthetic.a20", workdaySnapshot: workday)
    }
    func snapshot(_ current: M3ActualInterval?, history: [M3ActualInterval] = [],
                  pending: M3PendingPayload? = nil, reversePlans: Bool = false) -> M3DataSnapshot {
        let events: [M3ActionEvent] = pending.map {
            [.init(eventID: UUID(), idempotencyKey: UUID(), occurredAt: $0.updatedAt, kind: M3PendingPayload.eventKind,
                   payload: try! JSONEncoder().encode($0))]
        } ?? []
        return .init(plannedOccurrences: reversePlans ? seed.plannedOccurrences.reversed() : seed.plannedOccurrences,
            actualIntervals: history + (current.map { [$0] } ?? []),
            runtime: .init(deviceID: seed.runtime!.deviceID, configuration: seed.runtime!.configuration,
                session: nil, onboarding: nil, activeExecutionID: current?.executionID), quarantine: [],
            planDocuments: seed.planDocuments, actionEvents: events)
    }
    func pending(for id: UUID, current: M3ActualInterval, prompt: M3AskFirstPromptState = .visible,
                 revision: Int? = nil) -> M3PendingPayload {
        let occurrence = seed.plannedOccurrences.first { $0.occurrenceID == id }!
        let final = prompt == .hiddenAfterFinalRetry ? occurrence.startsAt.addingTimeInterval(120) : nil
        return .init(generationID: UUID(), occurrenceID: id, status: .awaitingDecision, revision: 1,
            createdAt: occurrence.startsAt, updatedAt: final ?? occurrence.startsAt,
            askFirst: .init(topology: .asymmetric, targetKind: occurrence.kind,
                planRevision: revision ?? occurrence.planRevision, occurrenceStartsAt: occurrence.startsAt,
                occurrenceEndsAt: occurrence.endsAt, initialBoundary: occurrence.startsAt,
                retryDelay: .oneMinute, finalRetryAt: final, promptState: prompt,
                continuingFocusExecutionID: current.kind == .focus ? current.executionID : nil))
    }
    func project(_ current: M3ActualInterval?, at seconds: TimeInterval, pending: M3PendingPayload? = nil,
                 reversePlans: Bool = false, deadline: M3TodayCurrentDeadline? = nil,
                 mode: M3TodayCurrentRestMode? = nil) throws -> M3TodayCurrentStatus {
        try M3TodayCurrentStatusProjector.project(
            snapshot: snapshot(current, pending: pending, reversePlans: reversePlans), day: day,
            observedAt: at(seconds), presentationID: UUID(), deadline: deadline,
            restMode: mode, allowsRestModeChange: mode != nil)
    }
}
#endif
