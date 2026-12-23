import Foundation
import GentleLoopCore

enum M3TodayCurrentStatusError: Error, Equatable, LocalizedError {
    case inconsistentCurrent, invalidPending, invalidTitle, invalidDeadline
    var errorDescription: String? {
        switch self {
        case .inconsistentCurrent: "Current execution evidence is inconsistent. Runtime actions are unavailable."
        case .invalidPending: "The pending decision no longer matches the recorded execution. Refresh to continue."
        case .invalidTitle: "The recorded occurrence title could not be verified."
        case .invalidDeadline: "The execution deadline could not be verified."
        }
    }
}

/// Runs only after recorded data events. The timeline reader supplies validated
/// evidence explanations; selection is always from the raw open Actual record,
/// never the planned occurrence at now or T2's filtered visible segments.
enum M3TodayCurrentStatusProjector {
    static func project(
        snapshot: M3DataSnapshot, day: M3TodayTimelineDay, observedAt now: Date,
        presentationID: UUID, deadline suppliedDeadline: M3TodayCurrentDeadline? = nil,
        restMode: M3TodayCurrentRestMode? = nil, canCommit: Bool = true,
        allowsRestModeChange: Bool = false
    ) throws -> M3TodayCurrentStatus {
        let validated = try M3TodayTimelineProjector.project(snapshot: snapshot, day: day, observedAt: now)
        guard now >= day.start, now < day.end else { throw M3TodayCurrentStatusError.inconsistentCurrent }
        let current = snapshot.actualIntervals.first { $0.endedAt == nil }
        guard snapshot.runtime?.activeExecutionID == current?.executionID,
              current == nil || current?.workdaySnapshot == day.workday,
              current == nil || validated.openActual?.interval == current else {
            throw M3TodayCurrentStatusError.inconsistentCurrent
        }
        let activeCoverage = day.workday.map { now >= $0.startsAt && now < $0.endsAt } ?? false
        if activeCoverage && current == nil { throw M3TodayCurrentStatusError.inconsistentCurrent }
        if let current, [.focus, .rest].contains(current.kind), !activeCoverage {
            // An old open record may be displayed at a stale boundary but never
            // becomes "schedule complete" merely because the clock advanced.
            guard now >= day.workday!.endsAt else { throw M3TodayCurrentStatusError.inconsistentCurrent }
        }
        let latestPending = try M3PendingPayload.current(in: snapshot.actionEvents)
        let pending = latestPending?.status == .awaitingDecision ? latestPending : nil
        let pendingOccurrence: M3PlannedOccurrence?
        if let pending, let details = pending.askFirst {
            guard let occurrence = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == pending.occurrenceID }),
                  occurrence.dateKey == day.dateKey,
                  occurrence.planRevision == details.planRevision,
                  occurrence.kind == details.targetKind,
                  occurrence.startsAt == details.occurrenceStartsAt,
                  occurrence.endsAt == details.occurrenceEndsAt,
                  now >= details.initialBoundary,
                  (details.continuingFocusExecutionID != nil
                    ? current?.kind == .focus && current?.executionID == details.continuingFocusExecutionID
                    : current?.kind == .idle), activeCoverage else {
                throw M3TodayCurrentStatusError.invalidPending
            }
            pendingOccurrence = occurrence
        } else { pendingOccurrence = nil }
        let pendingIdentity = pending.flatMap { value in value.askFirst.map { _ in
            M3TodayCurrentPendingIdentity(generationID: value.generationID,
                occurrenceID: value.occurrenceID, revision: value.revision)
        } }
        let token = M3TodayCurrentToken(presentationID: presentationID,
            executionID: current?.executionID, pending: pendingIdentity)
        let currentOccurrence: M3PlannedOccurrence?
        if let current, let occurrenceID = current.plannedOccurrenceID {
            guard let occurrence = snapshot.plannedOccurrences.first(where: { $0.occurrenceID == occurrenceID }),
                  occurrence.dateKey == day.dateKey,
                  occurrence.kind.rawValue == current.kind.rawValue else {
                throw M3TodayCurrentStatusError.inconsistentCurrent
            }
            currentOccurrence = occurrence
        } else { currentOccurrence = nil }
        let outcomes = try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).map(\.1)
        let continuesAfterSkip = current?.kind == .focus && outcomes.contains {
            $0.kind == .skipped && $0.continuingFocusExecutionID == current?.executionID
        }
        var validatedTitlePlans: [String: SelectedDayPlan] = [:]
        let title: String
        let explanation: String
        if let current {
            title = try currentOccurrence.map { try self.title(for: $0, in: snapshot, validatedPlans: &validatedTitlePlans) }
                ?? current.kind.rawValue.capitalized
            explanation = (validated.openActual?.explanation ?? "Recorded \(current.kind.rawValue.capitalized) state.")
                + (continuesAfterSkip ? " Focus continues after a skipped Rest." : "")
                + (pending != nil && pending?.askFirst == nil
                    ? " This pending record has no decision details. Runtime actions are unavailable." : "")
        } else if let workday = day.workday {
            if now < workday.startsAt {
                title = "Your schedule hasn’t started yet"
                explanation = "Time outside your schedule is not tracked."
            } else {
                title = "Today’s schedule is complete"
                explanation = "The recorded execution has ended. Time outside your schedule is not tracked."
            }
        } else {
            title = "No schedule today"
            explanation = "Time outside your schedule is not tracked."
        }
        // A11 may bind an occurrence before its authored start. It is already
        // current, so that same identity is neither next nor a new boundary.
        let futureOccurrences = snapshot.plannedOccurrences.filter {
            $0.dateKey == day.dateKey && $0.startsAt > now
                && $0.occurrenceID != currentOccurrence?.occurrenceID
        }
        let nextOccurrence = pendingOccurrence ?? futureOccurrences.min { $0.startsAt < $1.startsAt }
        let next = try nextOccurrence.map { occurrence in
            M3TodayCurrentNext(occurrenceID: occurrence.occurrenceID, kind: occurrence.kind,
                title: try self.title(for: occurrence, in: snapshot, validatedPlans: &validatedTitlePlans), startsAt: occurrence.startsAt,
                endsAt: occurrence.endsAt, isPending: pendingOccurrence != nil)
        }
        let deadline: Date?
        if let suppliedDeadline {
            guard let current, [.focus, .rest].contains(current.kind),
                  suppliedDeadline.executionID == current.executionID,
                  suppliedDeadline.endsAt.timeIntervalSinceReferenceDate.isFinite,
                  suppliedDeadline.endsAt > current.startedAt,
                  suppliedDeadline.endsAt <= day.workday!.endsAt else {
                throw M3TodayCurrentStatusError.invalidDeadline
            }
            deadline = pending == nil ? suppliedDeadline.endsAt : nil
        } else {
            // Focus extension during Pending has no countdown to the old plan end.
            // Rest deadlines must come from A11, which owns extension evidence.
            deadline = current?.kind == .focus && pending == nil && !continuesAfterSkip
                ? currentOccurrence?.endsAt : nil
        }
        // A future scheduled boundary is a reason to request new facts, never
        // proof that the next execution began. Extended Rest uses A11's end.
        let refreshAt: Date?
        if let workday = day.workday, now < workday.startsAt {
            refreshAt = workday.startsAt
        } else if pending == nil, let current,
                  [.focus, .idle].contains(current.kind) || (current.kind == .rest && deadline == nil) {
            refreshAt = futureOccurrences.map(\.startsAt).min()
        } else { refreshAt = nil }
        var actions: [M3TodayCurrentAction] = []
        func add(_ intent: M3TodayCurrentIntent, _ label: String) {
            actions.append(.init(intent: intent, label: label, token: token))
        }
        if canCommit, activeCoverage, let current,
           [.focus, .rest, .idle].contains(current.kind) {
            if let pending {
                if let details = pending.askFirst, pendingOccurrence != nil,
                   details.promptState == .visible, now < details.occurrenceEndsAt {
                    let label = details.targetKind.rawValue.capitalized
                    add(.startPending, "Start \(label)")
                    add(.skipPending, "Skip \(label)")
                    add(.hidePending, "Hide for now")
                }
            } else {
                if current.kind != .focus { add(.focusNow, "Focus Now") }
                if current.kind != .rest { add(.restNow, "Rest Now") }
                if [.focus, .rest].contains(current.kind), current.plannedOccurrenceID == nil,
                   current.provenanceKind == .manual { add(.endTemporary, "End") }
                if current.kind == .rest, allowsRestModeChange, let restMode {
                    add(restMode == .offScreen ? .onScreenRest : .offScreenRest,
                        restMode == .offScreen ? "Switch to On-screen" : "Switch to Off-screen")
                }
            }
        }
        let latestOutcome = outcomes.max { $0.resolvedAt < $1.resolvedAt }
        let outcome: String?
        if let latestOutcome, now.timeIntervalSince(latestOutcome.resolvedAt) <= 300 {
            let name = try snapshot.plannedOccurrences.first { $0.occurrenceID == latestOutcome.occurrenceID }
                .map { try self.title(for: $0, in: snapshot, validatedPlans: &validatedTitlePlans) } ?? "Occurrence"
            switch latestOutcome.kind {
            case .started: outcome = "\(name) started."
            case .skipped: outcome = "\(name) skipped."
            case .expiredNoResponse: outcome = "\(name) offer expired without a response."
            case .missedNoResponse: outcome = "\(name): Missed — no response."
            }
        } else { outcome = nil }
        return .init(observedAt: now, day: day, token: token, current: current,
            title: title, explanation: explanation, deadline: deadline, refreshAt: refreshAt,
            restMode: current?.kind == .rest ? restMode : nil,
            next: next, pending: pending, outcome: outcome, actions: actions)
    }

    private static func title(for occurrence: M3PlannedOccurrence, in snapshot: M3DataSnapshot,
                              validatedPlans: inout [String: SelectedDayPlan]) throws -> String {
        let plan: SelectedDayPlan
        if let cached = validatedPlans[occurrence.dateKey] { plan = cached }
        else {
            let documents = snapshot.planDocuments.filter { $0.dateKey == occurrence.dateKey }
            guard documents.count <= 1 else { throw M3TodayCurrentStatusError.invalidTitle }
            guard let document = documents.first else { return occurrence.kind.rawValue.capitalized }
            guard let decoded = try? JSONDecoder().decode(SelectedDayPlan.self, from: document.payload),
                  decoded.date.storageKey == occurrence.dateKey else {
                throw M3TodayCurrentStatusError.invalidTitle
            }
            do {
                if decoded.blocks.contains(where: {
                    (0..<1_440).contains($0.startMinute) && (1...1_440).contains($0.endMinute)
                        && (1...2).contains($0.endMinute - $0.startMinute)
                }) {
                    // Newly supported short civil spans need the same strict
                    // native context as persisted reads, all from this snapshot.
                    guard let data = snapshot.runtime?.configuration,
                          let evidence = decoded.resolutionEvidence else {
                        throw M3TodayCurrentStatusError.invalidTitle
                    }
                    let configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: data)
                    try configuration.validate()
                    guard evidence.anchorTimeZoneIdentifier == configuration.workdayCalendar?.anchorTimeZoneIdentifier else {
                        throw M3TodayCurrentStatusError.invalidTitle
                    }
                    try decoded.validateStructure(within: configuration.workday(for: decoded.date))
                    let version = M3SelectedDayResolutionDatabase.system.sample()
                    try M3SelectedDayPlanResolver.validateProjection(decoded,
                        occurrences: snapshot.plannedOccurrences.filter { $0.dateKey == occurrence.dateKey }, databaseVersion: version)
                    guard M3SelectedDayResolutionDatabase.system.sample() == version else {
                        throw M3TodayCurrentStatusError.invalidTitle
                    }
                } else {
                    // Preserve the existing conventional/legacy title policy.
                    try decoded.validate()
                }
            } catch { throw M3TodayCurrentStatusError.invalidTitle }
            plan = decoded
            validatedPlans[occurrence.dateKey] = plan
        }
        guard let block = plan.blocks.first(where: { $0.id == occurrence.occurrenceID }),
              block.kind.rawValue == occurrence.kind.rawValue else {
            throw M3TodayCurrentStatusError.invalidTitle
        }
        let note = block.note.trimmingCharacters(in: .whitespacesAndNewlines)
        return note.isEmpty ? occurrence.kind.rawValue.capitalized : note
    }
}
