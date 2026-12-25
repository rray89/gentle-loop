import Foundation
import GentleLoopCore

/// Builds Today from the day's saved plan and what its runs recorded.
///
/// `M3TodayTimelineProjector` and its companions read one complete journal
/// and refuse a day with a gap. A real day can span several runs, paused time
/// and time no run recorded, so this reads the merged day History shows and
/// calls elapsed workday time without a record Unknown.
enum TodayScheduledProjector {
    /// A Focus or Rest started by hand, which the runs do not know.
    struct ManualTimer: Equatable, Sendable {
        let id: UUID
        let isRest: Bool
        let startedAt: Date
        let endsAt: Date
    }

    struct Input {
        let now: Date
        let dateKey: String
        let timeZone: TimeZone
        let workday: M3WorkdaySnapshot?
        let plan: SelectedDayPlan
        let tomorrow: SelectedDayPlan?
        /// The zone the plans' minutes are in.
        let planTimeZone: TimeZone
        let recorded: M3ScheduledHistoryDay?
        let run: ScheduledRunNow?
        let block: ScheduledBlockInProgress?
        let restMode: ScheduledRestPresentationMode?
        let pausedToday: Bool
        let manual: ManualTimer?
        /// The controls the menu-bar panel offers now.
        let controls: [StatusControl]
    }

    static func project(_ input: Input) throws -> TodayScheduledViewState {
        let day = try M3TodayTimelineDay(
            dateKey: input.dateKey, timeZoneIdentifier: input.timeZone.identifier, workday: input.workday
        )
        let blocks = plannedBlocks(input.plan, in: input.planTimeZone, workday: input.workday)
        let timeline = makeTimeline(input, day: day, blocks: blocks)
        let (status, owner) = makeStatus(input, day: day, blocks: blocks)
        return .init(status: status, currentOwner: owner, timeline: timeline,
                     goals: makeGoals(input, day: day, blocks: blocks, timeline: timeline))
    }

    // MARK: Plan

    private struct Block {
        let occurrence: M3PlannedOccurrence
        let title: String
        /// Within the workday.
        let start: Date
        let end: Date
    }

    private static func plannedBlocks(
        _ plan: SelectedDayPlan, in zone: TimeZone, workday: M3WorkdaySnapshot?
    ) -> [Block] {
        guard let workday else { return [] }
        return occurrences(plan, in: zone).compactMap { block in
            let start = max(block.occurrence.startsAt, workday.startsAt), end = min(block.occurrence.endsAt, workday.endsAt)
            guard start < end else { return nil }
            return .init(occurrence: block.occurrence, title: block.title, start: start, end: end)
        }
    }

    private static func occurrences(_ plan: SelectedDayPlan, in zone: TimeZone) -> [Block] {
        plan.blocks.sorted { $0.startMinute < $1.startMinute }.compactMap { block in
            guard let start = try? SelectedDayPlanTime.instant(on: plan.date, minute: block.startMinute, in: zone),
                  let end = try? SelectedDayPlanTime.instant(on: plan.date, minute: block.endMinute, in: zone)
            else { return nil }
            let note = block.note.trimmingCharacters(in: .whitespacesAndNewlines)
            let kind = block.kind == .focus ? M3PlanKind.focus : .rest
            return .init(
                occurrence: .init(occurrenceID: block.id, dateKey: plan.date.storageKey, planRevision: plan.revision,
                                  kind: kind, startsAt: start, endsAt: end, anchorTimeZoneIdentifier: zone.identifier),
                title: note.isEmpty ? kind.rawValue.capitalized : note, start: start, end: end
            )
        }
    }

    // MARK: Timeline

    private static func makeTimeline(_ input: Input, day: M3TodayTimelineDay, blocks: [Block]) -> M3TodayTimelineProjection {
        let outcomes = Dictionary((input.recorded?.outcomes ?? []).map { ($0.occurrenceID, $0.kind) },
                                  uniquingKeysWith: { _, last in last })
        let planned = blocks.map { block in
            M3TodayTimelineSegment(
                id: "planned-\(block.occurrence.occurrenceID)", lane: .planned,
                kind: block.occurrence.kind == .focus ? .focus : .rest, start: block.start, end: block.end,
                source: .planned(block.occurrence),
                explanation: plannedText(block, outcome: outcomes[block.occurrence.occurrenceID])
            )
        }
        guard let workday = input.workday else {
            return .init(day: day, observedAt: input.now, planned: planned, completedActual: [],
                         openActual: nil, hiddenExecutionCount: 0)
        }
        var completed: [M3TodayTimelineSegment] = []
        var open: M3TodayTimelineOpenInterval?
        var hidden = 0
        // The last instant with a record so far.
        var cursor = workday.startsAt
        func markUnrecorded(until end: Date) {
            // Runs follow each other within a moment, not at one instant.
            guard end.timeIntervalSince(cursor) >= 1 else { return }
            let id = UUID.derived(from: cursor)
            completed.append(.init(
                id: "unrecorded-\(id)", lane: .actual, kind: .unknown, start: cursor, end: end,
                source: .actual(.init(executionID: id, kind: .unknown, startedAt: cursor, endedAt: end,
                                      plannedOccurrenceID: nil, reasonCode: "today.unrecorded", workdaySnapshot: workday)),
                explanation: "Gentle Loop has no record of this time."
            ))
        }
        for interval in input.recorded?.intervals ?? [] {
            let start = max(interval.start, workday.startsAt)
            let end = min(interval.end, workday.endsAt, input.now)
            guard start < end else { continue }
            markUnrecorded(until: start)
            cursor = max(cursor, end)
            let source = interval.source ?? .init(
                executionID: interval.executionID, kind: interval.kind, startedAt: interval.start,
                endedAt: interval.isOpen ? nil : interval.end, plannedOccurrenceID: nil,
                reasonCode: "today.reminders-paused", workdaySnapshot: workday
            )
            let text = actualText(interval, source: source)
            if interval.isOpen {
                open = .init(interval: source, lowerBound: start, upperBound: workday.endsAt, explanation: text)
            } else if isShortExecution(interval) {
                hidden += 1
            } else {
                // Another run's record can split one interval into pieces.
                completed.append(.init(
                    id: "actual-\(interval.executionID)-\(Int(start.timeIntervalSinceReferenceDate))", lane: .actual,
                    kind: interval.kind, start: start, end: end, source: .actual(source), explanation: text
                ))
            }
        }
        if open == nil { markUnrecorded(until: min(input.now, workday.endsAt)) }
        return .init(day: day, observedAt: input.now, planned: planned, completedActual: completed,
                     openActual: open, hiddenExecutionCount: hidden)
    }

    /// A Focus or Rest shorter than 5 seconds is kept in the records but not
    /// shown or counted.
    private static func isShortExecution(_ interval: M3ScheduledHistoryInterval) -> Bool {
        (interval.kind == .focus || interval.kind == .rest) && interval.end.timeIntervalSince(interval.start) < 5
    }

    private static func plannedText(_ block: Block, outcome: M3AskFirstOutcomeKind?) -> String {
        let kind = block.occurrence.kind.rawValue.capitalized
        let name = block.title == kind ? "Planned \(kind)." : "Planned \(kind): \(block.title)."
        switch outcome {
        case .skipped: return name + " You skipped it."
        case .missedNoResponse, .expiredNoResponse: return name + " It asked to start and got no answer."
        case .started, nil: return name
        }
    }

    private static func actualText(_ interval: M3ScheduledHistoryInterval, source: M3ActualInterval) -> String {
        switch interval.kind {
        case .focus:
            return source.plannedOccurrenceID == nil ? "Focus outside a planned block." : "Focus."
        case .rest:
            return source.plannedOccurrenceID == nil ? "Rest outside a planned block." : "Rest, On-screen or Off-screen."
        case .idle:
            return interval.remindersPaused ? "Reminders were paused for the day." : "Nothing was in progress."
        case .away:
            guard let data = source.evidencePayload,
                  let evidence = try? JSONDecoder().decode(M3AwayActualEvidence.self, from: data) else {
                return "Your Mac was locked, asleep or used by someone else."
            }
            let reasons = evidence.activeReasons.map { reason in
                switch reason {
                case .locked: "screen locked"
                case .machineSleeping: "Mac asleep"
                case .displaySleeping: "display asleep"
                case .switchedAwayFromThisSession: "another user's session was active"
                }
            }.sorted()
            return reasons.isEmpty ? "Your Mac was locked, asleep or used by someone else."
                : "Away: \(reasons.joined(separator: ", "))."
        case .unavailable:
            return ((try? M3TodayTimelineProjector.recoveryExplanation(for: source)) ?? nil)
                ?? "Gentle Loop was not running."
        case .unknown:
            return ((try? M3TodayTimelineProjector.recoveryExplanation(for: source)) ?? nil)
                ?? "What happened during this time could not be established."
        }
    }

    // MARK: Goals

    private static func makeGoals(
        _ input: Input, day: M3TodayTimelineDay, blocks: [Block], timeline: M3TodayTimelineProjection
    ) -> M3TodayGoalsProjection {
        let segments = timeline.completedActual + [timeline.openActual?.segment(at: input.now)].compactMap { $0 }
        func planned(_ kind: M3PlanKind) -> TimeInterval {
            blocks.filter { $0.occurrence.kind == kind }.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }
        }
        /// Whole minutes: the day is still going, and seconds would only flicker.
        func actual(_ kind: M3ActualKind) -> TimeInterval {
            let seconds = segments.filter { $0.kind == kind }.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }
            return (seconds / 60).rounded(.down) * 60
        }
        var reasons: [M3TodayGoalsSummaryReason] = []
        func add(_ kind: M3TodayGoalsSummaryReason.Kind, _ text: String) {
            reasons.append(.init(id: kind.rawValue, kind: kind, explanation: text,
                                 occurrenceID: nil, executionID: nil, evidenceIDs: []))
        }
        let planIDs = Set(blocks.map(\.occurrence.occurrenceID))
        let outcomes = Dictionary((input.recorded?.outcomes ?? []).filter { planIDs.contains($0.occurrenceID) }
            .map { ($0.occurrenceID, $0.kind) }, uniquingKeysWith: { _, last in last })
        let skipped = outcomes.values.filter { $0 == .skipped }.count
        if skipped > 0 {
            add(.skipped, "\(skipped) planned \(skipped == 1 ? "block was" : "blocks were") skipped. Planned time stays in the goals.")
        }
        let unanswered = outcomes.values.filter { $0 == .missedNoResponse || $0 == .expiredNoResponse }.count
        if unanswered > 0 {
            add(.missedNoResponse, "\(unanswered) planned \(unanswered == 1 ? "block" : "blocks") asked to start and got no answer.")
        }
        if let recorded = input.recorded, recorded.remindersPausedDuration > 0 {
            add(.remindersPaused, "Reminders were paused for part of the day. That time is Idle, not a missed Rest.")
        }
        if segments.contains(where: { $0.kind == .unavailable }) {
            add(.unavailable, "Gentle Loop was not running for part of the day. That time counts toward neither goal.")
        }
        if segments.contains(where: { $0.kind == .unknown }) {
            add(.unknown, "Part of the day has no reliable record. That time counts toward neither goal.")
        }
        return .init(day: day, observedAt: input.now, plannedFocusSeconds: planned(.focus),
                     plannedRestSeconds: planned(.rest), actualFocusSeconds: actual(.focus),
                     guidedRestSeconds: actual(.rest), awaySeconds: actual(.away),
                     excludedExecutionIDs: [], summaryReasons: reasons)
    }

    // MARK: Current status

    /// Actions name the run's state they were made for, not a render, so an
    /// unchanged status stays equal between refreshes.
    private static let presentationID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    private static func makeStatus(
        _ input: Input, day: M3TodayTimelineDay, blocks: [Block]
    ) -> (M3TodayCurrentStatus, TodayScheduledViewState.CurrentOwner) {
        let now = input.now
        let inWorkday = input.workday.map { $0.startsAt <= now && now < $0.endsAt } ?? false
        let running = inWorkday ? input.run?.current : nil
        let runs = running?.kind == .focus || running?.kind == .rest
        let owner: TodayScheduledViewState.CurrentOwner = input.manual == nil && runs ? .run : .manualTimer

        let current: M3ActualInterval?
        let title: String
        var explanation = ""
        var deadline: Date?
        if let manual = input.manual {
            let kind = manual.isRest ? M3ActualKind.rest : .focus
            current = .init(executionID: manual.id, kind: kind, startedAt: manual.startedAt, endedAt: nil,
                            plannedOccurrenceID: nil, provenanceKind: .manual, reasonCode: "today.manual",
                            workdaySnapshot: nil)
            title = kind.rawValue.capitalized
            deadline = manual.endsAt
            if inWorkday { explanation = "Started by hand. The schedule below still records the plan." }
        } else if let running, runs {
            current = running
            title = blocks.first { $0.occurrence.occurrenceID == running.plannedOccurrenceID }?.title
                ?? running.kind.rawValue.capitalized
            // While the next block's Ask waits, this one runs on past its end.
            deadline = input.run?.pending == nil ? input.block?.endsAt : nil
        } else if inWorkday, let workday = input.workday {
            if input.pausedToday {
                current = synthetic(.idle, workday: workday)
                title = "Reminders are paused for today"
                explanation = "This time is recorded as Idle. Reminders resume tomorrow, or when you resume them."
            } else if let running {
                current = running
                title = running.kind.rawValue.capitalized
                if running.kind == .idle, blocks.isEmpty { explanation = "Nothing is planned today." }
            } else {
                current = synthetic(.unavailable, workday: workday)
                title = "Today's plan is not running"
                explanation = "Nothing is being recorded right now."
            }
        } else {
            current = nil
            if let workday = input.workday {
                let isBefore = now < workday.startsAt
                title = isBefore ? "Your schedule hasn’t started yet" : "Today’s schedule is complete"
                explanation = (isBefore ? nil : tomorrowText(input)) ?? "Time outside your schedule is not tracked."
            } else {
                title = "No schedule today"
                explanation = tomorrowText(input) ?? "Time outside your schedule is not tracked."
            }
        }

        let pending = inWorkday ? input.run?.pending : nil
        let next = comingNext(input, blocks: blocks, current: current, pending: pending)
        let token = M3TodayCurrentToken(
            presentationID: presentationID, executionID: current?.executionID,
            pending: pending.map {
                M3TodayCurrentPendingIdentity(generationID: $0.generationID, occurrenceID: $0.occurrenceID,
                                              revision: $0.revision)
            }
        )
        var restMode: M3TodayCurrentRestMode?
        if owner == .run, running?.kind == .rest, let mode = input.restMode {
            restMode = mode == .onScreen ? .onScreen : .offScreen
        }
        let status = M3TodayCurrentStatus(
            observedAt: now, day: statusDay(day, manual: input.manual), token: token, current: current,
            title: title, explanation: explanation, deadline: deadline, refreshAt: nil,
            restMode: restMode,
            next: next, pending: pending, outcome: nil,
            // Outside the schedule only a timer already running has controls.
            actions: inWorkday || input.manual != nil
                ? actions(input, owner: owner, running: running, pending: pending).map {
                    M3TodayCurrentAction(intent: $0.0, label: $0.1, token: token)
                } : []
        )
        return (status, owner)
    }

    /// The status treats what is in progress as over at the workday's end.
    /// That is true of a run, not of a timer started by hand.
    private static func statusDay(_ day: M3TodayTimelineDay, manual: ManualTimer?) -> M3TodayTimelineDay {
        guard manual != nil else { return day }
        return (try? .init(dateKey: day.dateKey, timeZoneIdentifier: day.timeZoneIdentifier, workday: nil)) ?? day
    }

    private static func synthetic(_ kind: M3ActualKind, workday: M3WorkdaySnapshot) -> M3ActualInterval {
        .init(executionID: presentationID, kind: kind, startedAt: workday.startsAt, endedAt: nil,
              plannedOccurrenceID: nil, reasonCode: "today.no-run", workdaySnapshot: workday)
    }

    private static func comingNext(
        _ input: Input, blocks: [Block], current: M3ActualInterval?, pending: M3PendingPayload?
    ) -> M3TodayCurrentNext? {
        if let pending, let details = pending.askFirst {
            return .init(occurrenceID: pending.occurrenceID, kind: details.targetKind,
                         title: blocks.first { $0.occurrence.occurrenceID == pending.occurrenceID }?.title
                            ?? details.targetKind.rawValue.capitalized,
                         startsAt: details.occurrenceStartsAt, endsAt: details.occurrenceEndsAt, isPending: true)
        }
        // Paused: nothing later today starts.
        guard !input.pausedToday else { return nil }
        return blocks.first { $0.start > input.now && $0.occurrence.occurrenceID != current?.plannedOccurrenceID }.map {
            .init(occurrenceID: $0.occurrence.occurrenceID, kind: $0.occurrence.kind, title: $0.title,
                  startsAt: $0.start, endsAt: $0.end, isPending: false)
        }
    }

    private static func tomorrowText(_ input: Input) -> String? {
        guard let tomorrow = input.tomorrow, let first = occurrences(tomorrow, in: input.planTimeZone).first else { return nil }
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.timeZone = input.timeZone
        return "Next: Tomorrow · \(first.start.formatted(style)) · \(first.title)"
    }

    /// A waiting Ask offers only its own answers. Otherwise the panel's own
    /// controls are offered, without the one for the state already in
    /// progress; Focus Now on a scheduled Rest is the break screen's.
    private static func actions(
        _ input: Input, owner: TodayScheduledViewState.CurrentOwner, running: M3ActualInterval?, pending: M3PendingPayload?
    ) -> [(M3TodayCurrentIntent, String)] {
        if input.manual == nil, let details = pending?.askFirst {
            let kind = details.targetKind.rawValue.capitalized
            return [(.startPending, "Start \(kind)"), (.skipPending, "Skip \(kind)")]
        }
        if owner == .run, running?.kind == .rest {
            var actions: [(M3TodayCurrentIntent, String)] = [(.focusNow, "Focus Now")]
            switch input.restMode {
            case .onScreen: actions.append((.offScreenRest, "Show Break Screen"))
            case .offScreen: actions.append((.onScreenRest, "Switch to On-screen"))
            case nil: break
            }
            return actions
        }
        return input.controls.compactMap { control -> (M3TodayCurrentIntent, String)? in
            switch control {
            case .endFocus, .endRest: (.endTemporary, "End")
            case .showBreak: (.offScreenRest, "Show Break Screen")
            case .startFocus: (.focusNow, "Focus Now")
            case .startRest: (.restNow, "Rest Now")
            default: nil
            }
        }.filter { !(owner == .run && running?.kind == .focus && $0.0 == .focusNow) }
    }
}

private extension UUID {
    /// The same instant gives the same identity on every refresh.
    static func derived(from date: Date) -> UUID {
        var bits = date.timeIntervalSinceReferenceDate.bitPattern.bigEndian
        return withUnsafeBytes(of: &bits) { b in
            UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], 0, 0, 0, 0, 0, 0, 0, 1))
        }
    }
}
