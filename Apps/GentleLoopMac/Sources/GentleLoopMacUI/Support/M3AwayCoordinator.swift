import Foundation

import GentleLoopCore

struct M3AwayPlanSelection: Equatable, Sendable {
    let kind: M3ActualKind
    let occurrenceID: UUID?
    let workday: M3WorkdaySnapshot
}

struct M3AwayTrackingBoundary: Equatable, Sendable {
    let at: Date
    let startsTracking: Bool
    let workday: M3WorkdaySnapshot
}

protocol M3AwayPlanSelecting: Sendable {
    func selection(at date: Date) throws -> M3AwayPlanSelection?
    func trackingBoundaries(from start: Date, through end: Date) throws -> [M3AwayTrackingBoundary]
}

/// Uses the persisted configuration and selected-day occurrences. It is
/// shared by Temporal Lab recovery and the future native runtime owner.
struct ConfigurationM3AwayPlanSelector: M3AwayPlanSelecting {
    private let repository: any M3DataRepository
    private let fallbackTimeZone: TimeZone

    init(repository: any M3DataRepository, fallbackTimeZone: TimeZone = .current) {
        self.repository = repository
        self.fallbackTimeZone = fallbackTimeZone
    }

    func selection(at date: Date) throws -> M3AwayPlanSelection? {
        let (snapshot, configuration, zone) = try context()
        let day = Self.day(at: date, in: zone)
        guard let window = try configuration.workWindow(on: day, fallbackTimeZone: zone),
              window.contains(date) else { return nil }
        let covering = snapshot.plannedOccurrences.filter {
            $0.dateKey == day.storageKey && $0.startsAt <= date && date < $0.endsAt
        }
        guard covering.count <= 1 else { throw M3DataRepositoryError.plannedOverlap }
        let occurrence = covering.first
        return M3AwayPlanSelection(
            kind: occurrence.map { $0.kind == .focus ? .focus : .rest } ?? .idle,
            occurrenceID: occurrence?.occurrenceID,
            workday: M3WorkdaySnapshot(
                ruleID: window.ruleID,
                ruleRevision: window.ruleRevision,
                localDayKey: window.localDayKey,
                startsAt: window.startAt,
                endsAt: window.endAt,
                timeZoneIdentifier: window.timeZoneIdentifier
            )
        )
    }

    func trackingBoundaries(from start: Date, through end: Date) throws -> [M3AwayTrackingBoundary] {
        guard end >= start else { return [] }
        let (_, configuration, zone) = try context()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var localDayStart = calendar.startOfDay(for: start)
        let lastLocalDayStart = calendar.startOfDay(for: end)
        var boundaries: [M3AwayTrackingBoundary] = []
        // Enumerate through the end's anchor-zone local day. Comparing UTC
        // midnights can skip a local date when the anchor zone is far ahead.
        for _ in 0..<3_660 {
            let day = Self.day(at: localDayStart, in: zone)
            if let window = try configuration.workWindow(on: day, fallbackTimeZone: zone) {
                let value = M3WorkdaySnapshot(
                    ruleID: window.ruleID,
                    ruleRevision: window.ruleRevision,
                    localDayKey: window.localDayKey,
                    startsAt: window.startAt,
                    endsAt: window.endAt,
                    timeZoneIdentifier: window.timeZoneIdentifier
                )
                if window.startAt > start, window.startAt <= end {
                    boundaries.append(M3AwayTrackingBoundary(at: window.startAt, startsTracking: true, workday: value))
                }
                if window.endAt > start, window.endAt <= end {
                    boundaries.append(M3AwayTrackingBoundary(at: window.endAt, startsTracking: false, workday: value))
                }
            }
            guard localDayStart < lastLocalDayStart else { break }
            guard let nextLocalDayStart = calendar.date(byAdding: .day, value: 1, to: localDayStart),
                  nextLocalDayStart > localDayStart else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            localDayStart = nextLocalDayStart
        }
        return boundaries.sorted {
            if $0.at != $1.at { return $0.at < $1.at }
            return !$0.startsTracking && $1.startsTracking
        }
    }

    private func context() throws -> (M3DataSnapshot, GentleLoopConfiguration, TimeZone) {
        let snapshot = try repository.loadSnapshot()
        guard let runtime = snapshot.runtime, runtime.session == nil,
              runtime.onboarding == nil else {
            throw M3DataRepositoryError.invalidRuntimeLink
        }
        let configuration: GentleLoopConfiguration
        do {
            configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
            try configuration.validate()
        } catch {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        let zoneID = configuration.workdayCalendar?.anchorTimeZoneIdentifier
            ?? snapshot.plannedOccurrences.first?.anchorTimeZoneIdentifier
            ?? fallbackTimeZone.identifier
        guard let zone = TimeZone(identifier: zoneID) else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        return (snapshot, configuration, zone)
    }

    private static func day(at date: Date, in zone: TimeZone) -> SelectedDayPlanDate {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return SelectedDayPlanDate(year: parts.year!, month: parts.month!, day: parts.day!)
    }
}

enum M3AwayCoordinatorError: Error, Equatable {
    case invalidBoundary
    case staleBoundary
    case runtimeUnavailable
    case actionWhileAway
}

private enum M3AwayStableIDNamespace: UInt64 {
    case labBoundary = 0
    case lifecycleCommand = 1
    case pendingTransition = 2
    case workdayEdgeSource = 3
    case protectedStateTransition = 4
}

/// Serializes definite Away evidence, Workday intersections, current-time
/// recovery, and native runtime actions on the main actor.
@MainActor
final class M3AwayCoordinator {
    private let repository: any M3DataRepository
    private let planSelector: any M3AwayPlanSelecting
    private let readClock: @MainActor () -> ClockReading
    private let applyRuntime: (M3RuntimeAction) throws -> M3ActualTransitionResult
    private let makeID: () -> UUID

    private(set) var activeReasons: Set<M3AwayReason> = []
    private(set) var lifecycleIntervalID: UUID?
    private var eventStreamID: UUID
    private var labStreamID: UUID
    private var eventOrder: UInt64
    private var lastBoundaryAt: Date?
    private var sourceOrders: [UUID: UInt64] = [:]
    private var commandsBySourceEvent: [UUID: M3LifecycleBoundaryCommand] = [:]
    private var labSourceOrder: UInt64 = 0

    init(
        repository: any M3DataRepository,
        planSelector: any M3AwayPlanSelecting,
        readClock: @escaping @MainActor () -> ClockReading,
        applyRuntime: @escaping (M3RuntimeAction) throws -> M3ActualTransitionResult,
        makeID: @escaping () -> UUID = UUID.init
    ) throws {
        self.repository = repository
        self.planSelector = planSelector
        self.readClock = readClock
        self.applyRuntime = applyRuntime
        self.makeID = makeID

        let snapshot = try repository.loadSnapshot()
        let pending = try M3PendingPayload.current(in: snapshot.actionEvents)
        let latest = try M3LifecycleBoundaryCheckpoint.latest(in: snapshot.actionEvents)
        let open = snapshot.lifecycleIntervals.first(where: { $0.endedAt == nil })
        if let latest {
            let checkpoint = latest.1
            guard checkpoint.pending == pending,
                  Set(checkpoint.activeReasons).count == checkpoint.activeReasons.count,
                  checkpoint.lifecycleIntervalID == open?.intervalID,
                  checkpoint.activeReasons.isEmpty == (open == nil) else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            eventStreamID = checkpoint.eventStreamID
            eventOrder = checkpoint.eventOrder
            lastBoundaryAt = checkpoint.reading.wallTime
            sourceOrders[checkpoint.sourceEventStreamID] = checkpoint.sourceEventOrder
        } else {
            guard snapshot.lifecycleIntervals.isEmpty else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            eventStreamID = makeID()
            eventOrder = 0
        }
        labStreamID = makeID()
        if let open {
            guard open.kind == .away, let data = open.evidencePayload,
                  let evidence = try? JSONDecoder().decode(M3AwayLifecycleEvidence.self, from: data),
                  evidence.version == M3AwayLifecycleEvidence.currentVersion,
                  !evidence.activeReasons.isEmpty,
                  let checkpoint = latest?.1,
                  evidence.activeReasons == checkpoint.activeReasons,
                  evidence.lastEvent.eventID == checkpoint.sourceEventID,
                  evidence.lastEvent.streamID == checkpoint.sourceEventStreamID,
                  evidence.lastEvent.order == checkpoint.sourceEventOrder,
                  evidence.lastEvent.at == checkpoint.reading.wallTime else {
                throw M3DataRepositoryError.invalidTypedPayload
            }
            lifecycleIntervalID = open.intervalID
            activeReasons = Set(evidence.activeReasons)
            lastBoundaryAt = max(lastBoundaryAt ?? open.startedAt, evidence.lastEvent.at)
            sourceOrders[evidence.lastEvent.streamID] = max(
                sourceOrders[evidence.lastEvent.streamID] ?? 0,
                evidence.lastEvent.order
            )
        } else {
            lifecycleIntervalID = nil
        }
    }

    var sortedActiveReasons: [M3AwayReason] {
        activeReasons.sorted { $0.rawValue < $1.rawValue }
    }

    func applyRuntimeAction(_ action: M3RuntimeAction) throws -> M3ActualTransitionResult {
        guard activeReasons.isEmpty else { throw M3AwayCoordinatorError.actionWhileAway }
        return try applyRuntime(action)
    }

    /// Builds an immutable synthetic event for the Temporal Lab controls; it
    /// enters the same receive path as the system monitor adapter.
    func makeLabBoundary(
        change: SystemAwayBoundary.Change,
        reading: ClockReading? = nil
    ) -> SystemAwayBoundary {
        labSourceOrder += 1
        let prior = activeReasons
        let next: Set<M3AwayReason>
        switch change {
        case let .reasonsChanged(added, removed):
            next = (prior.union(added)).subtracting(removed)
        case .timeContextChanged:
            next = prior
        }
        return SystemAwayBoundary(
            reading: reading ?? readClock(),
            eventID: stableID(stream: labStreamID, order: labSourceOrder, namespace: .labBoundary),
            eventStreamID: labStreamID,
            eventOrder: labSourceOrder,
            change: change,
            activeReasons: next.sorted { $0.rawValue < $1.rawValue }
        )
    }

    @discardableResult
    func receive(_ boundary: SystemAwayBoundary) throws -> M3LifecycleBoundaryReceipt? {
        if let command = commandsBySourceEvent[boundary.eventID] {
            guard commandMatches(command, boundary: boundary) else {
                throw M3AwayCoordinatorError.invalidBoundary
            }
            return try commit(command)
        }
        if let command = try persistedCommand(for: boundary) {
            return try commit(command)
        }
        if boundary.eventOrder <= (sourceOrders[boundary.eventStreamID] ?? 0) {
            return nil
        }
        guard boundary.reading.wallTime.timeIntervalSinceReferenceDate.isFinite,
              boundary.reading.continuousTime.seconds.isFinite else {
            throw M3AwayCoordinatorError.invalidBoundary
        }

        switch boundary.change {
        case .timeContextChanged:
            if !activeReasons.isEmpty {
                guard boundary.activeReasons == sortedActiveReasons else {
                    throw M3AwayCoordinatorError.invalidBoundary
                }
                _ = try reconcileWhileAway(through: boundary.reading, includeStartAtEnd: true)
                let receipt = try syncAwayProjection(at: boundary.reading, source: boundary)
                recordSourceOrder(boundary)
                return receipt
            }
            guard boundary.activeReasons.isEmpty else { throw M3AwayCoordinatorError.invalidBoundary }
            let receipt = try syncCurrentTime(at: boundary.reading, source: boundary)
            recordSourceOrder(boundary)
            return receipt

        case let .reasonsChanged(added, removed):
            let addSet = Set(added)
            let removeSet = Set(removed)
            guard addSet.count == added.count, removeSet.count == removed.count,
                  addSet.isDisjoint(with: removeSet) else {
                throw M3AwayCoordinatorError.invalidBoundary
            }
            let expected = activeReasons.union(addSet).subtracting(removeSet)
            guard expected == Set(boundary.activeReasons),
                  boundary.activeReasons.count == Set(boundary.activeReasons).count else {
                throw M3AwayCoordinatorError.invalidBoundary
            }
            guard !addSet.isEmpty || !removeSet.isEmpty else {
                recordSourceOrder(boundary)
                return nil
            }
            guard expected != activeReasons else {
                recordSourceOrder(boundary)
                return nil
            }
            if !activeReasons.isEmpty, expected.isEmpty {
                _ = try reconcileWhileAway(through: boundary.reading, includeStartAtEnd: false)
            }
            let reasonChange: M3AwayReasonChange = .reasonsChanged(
                added: added.sorted { $0.rawValue < $1.rawValue },
                removed: removed.sorted { $0.rawValue < $1.rawValue }
            )
            let kind: M3LifecycleBoundaryKind = .reasonsChanged(
                added: added.sorted { $0.rawValue < $1.rawValue },
                removed: removed.sorted { $0.rawValue < $1.rawValue }
            )
            let result = try applyReasonChange(
                boundary: boundary,
                activeAfter: expected,
                reasonChange: reasonChange,
                kind: kind
            )
            recordSourceOrder(boundary)
            return result
        }
    }

    /// Explicit Lab time advancement. Only tracking edges are materialized;
    /// planned block edges never create Focus/Rest transitions while Away.
    @discardableResult
    func advanceWorkday(to reading: ClockReading) throws -> M3LifecycleBoundaryReceipt? {
        guard !activeReasons.isEmpty else { return nil }
        return try reconcileWhileAway(through: reading, includeStartAtEnd: true)
    }

    private func applyReasonChange(
        boundary: SystemAwayBoundary,
        activeAfter: Set<M3AwayReason>,
        reasonChange: M3AwayReasonChange,
        kind: M3LifecycleBoundaryKind
    ) throws -> M3LifecycleBoundaryReceipt {
        let current = try repository.loadSnapshot()
        let openLifecycle = current.lifecycleIntervals.first(where: { $0.endedAt == nil })
        let newLifeID = openLifecycle?.intervalID ?? makeID()
        let reading = boundary.reading
        let event = M3AwayReasonEvent(
            eventID: boundary.eventID,
            streamID: boundary.eventStreamID,
            order: boundary.eventOrder,
            at: reading.wallTime,
            change: reasonChange
        )
        let priorEvidence = try openLifecycle.map(decodeEvidence)
        let history = (priorEvidence?.history ?? []) + [event]
        let evidence = M3AwayLifecycleEvidence(
            activeReasons: Array(activeAfter), lastEvent: event, history: history
        )
        let lifecycle = M3LifecycleInterval(
            intervalID: newLifeID,
            kind: .away,
            startedAt: openLifecycle?.startedAt ?? reading.wallTime,
            endedAt: activeAfter.isEmpty ? reading.wallTime : nil,
            reasonCode: lifecycleReasonCode(history),
            evidencePayload: try Self.encoder.encode(evidence)
        )

        let actualMutation: M3LifecycleActualMutation
        if activeReasons.isEmpty && !activeAfter.isEmpty {
            let selection = try planSelector.selection(at: reading.wallTime)
            actualMutation = .replace(opening: try selection.map {
                try awayActual(at: reading.wallTime, selection: $0,
                               lifecycleID: newLifeID, reasons: activeAfter)
            })
        } else if !activeReasons.isEmpty && activeAfter.isEmpty {
            let selection = try planSelector.selection(at: reading.wallTime)
            actualMutation = .replace(opening: try selection.map {
                try recoveredActual(at: reading.wallTime, selection: $0)
            })
        } else {
            actualMutation = .preserve
        }
        let pending = try pendingTransition(in: current, activeAfter: activeAfter, at: reading.wallTime,
                                            order: eventOrder + 1)
        let command = try makeCommand(
            eventID: stableID(stream: eventStreamID, order: eventOrder + 1, namespace: .lifecycleCommand),
            sourceEventID: boundary.eventID,
            sourceEventStreamID: boundary.eventStreamID,
            sourceEventOrder: boundary.eventOrder,
            reading: reading,
            kind: kind,
            activeReasons: activeAfter,
            actualMutation: actualMutation,
            lifecycleMutation: .upsert(lifecycle),
            pendingTransition: pending,
            snapshot: current
        )
        return try commit(command)
    }

    private func reconcileWhileAway(
        through reading: ClockReading,
        includeStartAtEnd: Bool
    ) throws -> M3LifecycleBoundaryReceipt? {
        guard !activeReasons.isEmpty, let lifecycleIntervalID,
              let start = lastBoundaryAt else { return nil }
        guard reading.wallTime >= start else { return nil }
        let boundaries = try planSelector.trackingBoundaries(from: start, through: reading.wallTime)
            .filter { $0.at > start && ($0.at < reading.wallTime || (includeStartAtEnd || !$0.startsTracking) && $0.at == reading.wallTime) }
        var lastReceipt: M3LifecycleBoundaryReceipt?
        for boundary in boundaries {
            let snapshot = try repository.loadSnapshot()
            let openActual = snapshot.actualIntervals.first(where: { $0.endedAt == nil })
            let actualMutation: M3LifecycleActualMutation
            if boundary.startsTracking {
                let selection = try planSelector.selection(at: boundary.at)
                guard selection != nil else { continue }
                actualMutation = .replace(opening: try selection.map {
                    try awayActual(at: boundary.at, selection: $0,
                                   lifecycleID: lifecycleIntervalID, reasons: activeReasons)
                })
            } else if openActual?.kind == .away {
                actualMutation = .replace(opening: nil)
            } else {
                continue
            }
            let sourceID = stableID(stream: eventStreamID, order: eventOrder + 1, namespace: .workdayEdgeSource)
            if let command = commandsBySourceEvent[sourceID] {
                lastReceipt = try commit(command)
                continue
            }
            let change: M3AwayReasonChange = boundary.startsTracking ? .workdayStarted : .workdayEnded
            let event = M3AwayReasonEvent(
                eventID: sourceID, streamID: eventStreamID, order: eventOrder + 1,
                at: boundary.at, change: change
            )
            let oldLife = try snapshot.lifecycleIntervals.first(where: { $0.endedAt == nil }).map(decodeEvidence)
            guard let oldLife else { throw M3DataRepositoryError.invalidTypedPayload }
            let evidence = M3AwayLifecycleEvidence(
                activeReasons: Array(activeReasons), lastEvent: event, history: oldLife.history + [event]
            )
            let interval = M3LifecycleInterval(
                intervalID: lifecycleIntervalID, kind: .away,
                startedAt: snapshot.lifecycleIntervals.first(where: { $0.endedAt == nil })!.startedAt,
                endedAt: nil, reasonCode: lifecycleReasonCode(evidence.history),
                evidencePayload: try Self.encoder.encode(evidence)
            )
            let pending = try pendingTransition(in: snapshot, activeAfter: activeReasons,
                                                at: boundary.at, order: eventOrder + 1)
            let command = try makeCommand(
                eventID: stableID(stream: eventStreamID, order: eventOrder + 1, namespace: .lifecycleCommand),
                sourceEventID: sourceID, sourceEventStreamID: eventStreamID,
                sourceEventOrder: eventOrder + 1,
                reading: ClockReading(wallTime: boundary.at, continuousTime: reading.continuousTime),
                kind: boundary.startsTracking ? .workdayStarted : .workdayEnded,
                activeReasons: activeReasons,
                actualMutation: actualMutation,
                lifecycleMutation: .upsert(interval),
                pendingTransition: pending,
                snapshot: snapshot
            )
            lastReceipt = try commit(command)
        }
        return lastReceipt
    }

    private func syncAwayProjection(at reading: ClockReading, source: SystemAwayBoundary) throws -> M3LifecycleBoundaryReceipt? {
        guard let lifecycleIntervalID else { return nil }
        let snapshot = try repository.loadSnapshot()
        let current = snapshot.actualIntervals.first(where: { $0.endedAt == nil })
        let selection = try planSelector.selection(at: reading.wallTime)
        let matches = (selection == nil && current == nil)
            || (selection != nil && current?.kind == .away
                && current?.workdaySnapshot?.localDayKey == selection?.workday.localDayKey)
        guard !matches else { return nil }
        let mutation: M3LifecycleActualMutation
        if let selection {
            mutation = .replace(opening: try awayActual(
                at: reading.wallTime, selection: selection,
                lifecycleID: lifecycleIntervalID, reasons: activeReasons
            ))
        } else if current != nil {
            mutation = .replace(opening: nil)
        } else {
            mutation = .preserve
        }
        let evidence = try snapshot.lifecycleIntervals.first(where: { $0.endedAt == nil }).map(decodeEvidence)
        guard let evidence else { throw M3DataRepositoryError.invalidTypedPayload }
        let event = M3AwayReasonEvent(
            eventID: source.eventID, streamID: source.eventStreamID, order: source.eventOrder,
            at: reading.wallTime, change: .timeContextChanged
        )
        let updated = M3AwayLifecycleEvidence(
            activeReasons: Array(activeReasons), lastEvent: event, history: evidence.history + [event]
        )
        let open = snapshot.lifecycleIntervals.first(where: { $0.endedAt == nil })!
        let interval = M3LifecycleInterval(
            intervalID: open.intervalID, kind: .away, startedAt: open.startedAt,
            endedAt: nil, reasonCode: lifecycleReasonCode(updated.history),
            evidencePayload: try Self.encoder.encode(updated)
        )
        let command = try makeCommand(
            eventID: stableID(stream: eventStreamID, order: eventOrder + 1, namespace: .lifecycleCommand),
            sourceEventID: source.eventID, sourceEventStreamID: source.eventStreamID,
            sourceEventOrder: source.eventOrder, reading: reading,
            kind: .timeContextChanged, activeReasons: activeReasons,
            actualMutation: mutation, lifecycleMutation: .upsert(interval),
            pendingTransition: try pendingTransition(in: snapshot, activeAfter: activeReasons,
                                                     at: reading.wallTime, order: eventOrder + 1),
            snapshot: snapshot
        )
        return try commit(command)
    }

    private func syncCurrentTime(at reading: ClockReading, source: SystemAwayBoundary) throws -> M3LifecycleBoundaryReceipt? {
        let snapshot = try repository.loadSnapshot()
        guard let runtime = snapshot.runtime else { throw M3AwayCoordinatorError.runtimeUnavailable }
        let current = snapshot.actualIntervals.first(where: { $0.endedAt == nil })
        let selection = try planSelector.selection(at: reading.wallTime)
        if let current, let selection,
           current.kind == selection.kind, current.plannedOccurrenceID == selection.occurrenceID,
           current.workdaySnapshot?.localDayKey == selection.workday.localDayKey {
            return nil
        }
        if current == nil && selection == nil { return nil }
        let opening = try selection.map { try recoveredActual(at: reading.wallTime, selection: $0) }
        let mutation: M3LifecycleActualMutation = current == nil && opening == nil
            ? .preserve : .replace(opening: opening)
        let command = try makeCommand(
            eventID: stableID(stream: eventStreamID, order: eventOrder + 1, namespace: .lifecycleCommand),
            sourceEventID: source.eventID, sourceEventStreamID: source.eventStreamID,
            sourceEventOrder: source.eventOrder, reading: reading,
            kind: .timeContextChanged, activeReasons: [],
            actualMutation: mutation, lifecycleMutation: .preserve,
            pendingTransition: try pendingTransition(in: snapshot, activeAfter: [],
                                                     at: reading.wallTime, order: eventOrder + 1),
            snapshot: snapshot
        )
        _ = runtime
        return try commit(command)
    }

    private func pendingTransition(
        in snapshot: M3DataSnapshot,
        activeAfter: Set<M3AwayReason>,
        at date: Date,
        order: UInt64
    ) throws -> M3PendingTransition {
        let current = try M3PendingPayload.current(in: snapshot.actionEvents)
        guard !activeAfter.isEmpty,
              current?.status == .awaitingDecision,
              let current else {
            return M3PendingTransition(expected: current, replacement: current, eventID: nil)
        }
        let replacement = M3PendingPayload(
            generationID: current.generationID, occurrenceID: current.occurrenceID,
            status: .interruptedByAway, revision: current.revision + 1,
            createdAt: current.createdAt, updatedAt: date,
            askFirst: current.askFirst
        )
        return M3PendingTransition(
            expected: current, replacement: replacement,
            eventID: stableID(stream: eventStreamID, order: order, namespace: .pendingTransition)
        )
    }

    private func makeCommand(
        eventID: UUID,
        sourceEventID: UUID,
        sourceEventStreamID: UUID,
        sourceEventOrder: UInt64,
        reading: ClockReading,
        kind: M3LifecycleBoundaryKind,
        activeReasons: Set<M3AwayReason>,
        actualMutation: M3LifecycleActualMutation,
        lifecycleMutation: M3LifecycleIntervalMutation,
        pendingTransition: M3PendingTransition,
        snapshot: M3DataSnapshot
    ) throws -> M3LifecycleBoundaryCommand {
        guard let runtime = snapshot.runtime, runtime.session == nil,
              runtime.onboarding == nil else {
            throw M3AwayCoordinatorError.runtimeUnavailable
        }
        let openActual = snapshot.actualIntervals.first(where: { $0.endedAt == nil })
        let openLife = snapshot.lifecycleIntervals.first(where: { $0.endedAt == nil })
        let nextOrder = eventOrder + 1
        guard nextOrder > eventOrder else { throw M3AwayCoordinatorError.staleBoundary }
        let command = M3LifecycleBoundaryCommand(
            operationID: eventID, eventID: eventID,
            eventStreamID: eventStreamID, eventOrder: nextOrder,
            sourceEventID: sourceEventID, sourceEventStreamID: sourceEventStreamID,
            sourceEventOrder: sourceEventOrder, reading: reading,
            configurationToken: runtime.configuration.base64EncodedString(),
            kind: kind, activeReasons: Array(activeReasons),
            expectedSessionRevision: runtime.sessionRevision,
            expectedExecutionID: openActual?.executionID,
            expectedLifecycleIntervalID: openLife?.intervalID,
            actualMutation: actualMutation, lifecycleMutation: lifecycleMutation,
            pendingTransition: pendingTransition,
            protectedRestTransition: try protectedRestTransition(
                in: snapshot, activeAfter: Set(activeReasons), at: reading.wallTime, order: nextOrder
            )
        )
        try command.validateShape()
        return command
    }

    private func protectedRestTransition(
        in snapshot: M3DataSnapshot,
        activeAfter: Set<M3AwayReason>,
        at date: Date,
        order: UInt64
    ) throws -> M3ProtectedRestStateTransition? {
        guard !activeAfter.isEmpty,
              let current = try M3ProtectedRestState.current(in: snapshot.actionEvents),
              current.isUnresolved,
              try M3ScheduledRestResolution.winner(
                for: current.generationID,
                in: snapshot.actionEvents
              ) == nil else {
            return nil
        }
        guard date >= current.updatedAt else { throw M3AwayCoordinatorError.staleBoundary }
        let replacement = M3ProtectedRestState(
            generationID: current.generationID,
            revision: current.revision + 1,
            occurrenceID: current.occurrenceID,
            planRevision: current.planRevision,
            occurrenceStartsAt: current.occurrenceStartsAt,
            occurrenceEndsAt: current.occurrenceEndsAt,
            workday: current.workday,
            originExecutionID: current.originExecutionID,
            originKind: current.originKind,
            strategy: current.strategy,
            firstDelayedAt: current.firstDelayedAt,
            updatedAt: date,
            protectedBundleIdentifier: current.protectedBundleIdentifier,
            protectionReason: current.protectionReason,
            phase: .interruptedByAway
        )
        return M3ProtectedRestStateTransition(
            expected: current,
            replacement: replacement,
            eventID: stableID(stream: eventStreamID, order: order, namespace: .protectedStateTransition)
        )
    }

    private func awayActual(
        at date: Date,
        selection: M3AwayPlanSelection,
        lifecycleID: UUID,
        reasons: Set<M3AwayReason>
    ) throws -> M3ActualInterval {
        M3ActualInterval(
            executionID: makeID(), kind: .away, startedAt: date, endedAt: nil,
            plannedOccurrenceID: nil, reasonCode: awayReasonCode(reasons),
            evidencePayload: try Self.encoder.encode(M3AwayActualEvidence(
                lifecycleIntervalID: lifecycleID, activeReasons: Array(reasons), signalAt: date
            )),
            workdaySnapshot: selection.workday
        )
    }

    private func recoveredActual(at date: Date, selection: M3AwayPlanSelection) throws -> M3ActualInterval {
        M3ActualInterval(
            executionID: makeID(), kind: selection.kind, startedAt: date, endedAt: nil,
            plannedOccurrenceID: selection.occurrenceID, reasonCode: "currentTimeSyncAfterAway",
            workdaySnapshot: selection.workday
        )
    }

    private func decodeEvidence(_ interval: M3LifecycleInterval) throws -> M3AwayLifecycleEvidence {
        guard let payload = interval.evidencePayload,
              let evidence = try? JSONDecoder().decode(M3AwayLifecycleEvidence.self, from: payload),
              evidence.version == M3AwayLifecycleEvidence.currentVersion else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        return evidence
    }

    private func lifecycleReasonCode(_ events: [M3AwayReasonEvent]) -> String {
        let reasons = Set(events.flatMap { event -> [M3AwayReason] in
            switch event.change {
            case let .added(reason): [reason]
            case let .removed(reason): [reason]
            case let .reasonsChanged(added, removed): added + removed
            case .timeContextChanged, .workdayStarted, .workdayEnded: []
            }
        })
        return "away." + reasons.sorted { $0.rawValue < $1.rawValue }.map(\.rawValue).joined(separator: "+")
    }

    private func awayReasonCode(_ reasons: Set<M3AwayReason>) -> String {
        "away." + reasons.sorted { $0.rawValue < $1.rawValue }.map(\.rawValue).joined(separator: "+")
    }

    private func persistedCommand(for boundary: SystemAwayBoundary) throws -> M3LifecycleBoundaryCommand? {
        let snapshot = try repository.loadSnapshot()
        guard let (event, _) = try M3LifecycleBoundaryCheckpoint.matchingSourceEvent(
                  in: snapshot.actionEvents, eventID: boundary.eventID,
                  streamID: boundary.eventStreamID, order: boundary.eventOrder
              ),
              let receipt = snapshot.actionReceipts.first(where: { $0.operationID == event.idempotencyKey }) else {
            return nil
        }
        let command: M3LifecycleBoundaryCommand
        do { command = try JSONDecoder().decode(M3LifecycleBoundaryCommand.self, from: receipt.requestData) }
        catch { throw M3DataRepositoryError.invalidTypedPayload }
        guard commandMatches(command, boundary: boundary) else {
            throw M3DataRepositoryError.invalidTypedPayload
        }
        return command
    }

    private func commandMatches(
        _ command: M3LifecycleBoundaryCommand,
        boundary: SystemAwayBoundary
    ) -> Bool {
        guard command.sourceEventID == boundary.eventID,
              command.sourceEventStreamID == boundary.eventStreamID,
              command.sourceEventOrder == boundary.eventOrder,
              command.reading == boundary.reading,
              command.activeReasons == boundary.activeReasons else {
            return false
        }
        switch (boundary.change, command.kind) {
        case (.timeContextChanged, .timeContextChanged):
            return true
        case let (.reasonsChanged(added, removed), .reasonsChanged(commandAdded, commandRemoved)):
            return added.sorted { $0.rawValue < $1.rawValue } == commandAdded
                && removed.sorted { $0.rawValue < $1.rawValue } == commandRemoved
        default:
            return false
        }
    }

    private func commit(_ command: M3LifecycleBoundaryCommand) throws -> M3LifecycleBoundaryReceipt {
        commandsBySourceEvent[command.sourceEventID] = command
        let receipt = try repository.applyLifecycleBoundary(command: command)
        eventOrder = max(eventOrder, command.eventOrder)
        eventStreamID = command.eventStreamID
        lastBoundaryAt = command.reading.wallTime
        activeReasons = Set(command.activeReasons)
        lifecycleIntervalID = receipt.lifecycleIntervalID
        sourceOrders[command.sourceEventStreamID] = max(
            sourceOrders[command.sourceEventStreamID] ?? 0,
            command.sourceEventOrder
        )
        return receipt
    }

    private func recordSourceOrder(_ boundary: SystemAwayBoundary) {
        sourceOrders[boundary.eventStreamID] = max(
            sourceOrders[boundary.eventStreamID] ?? 0,
            boundary.eventOrder
        )
    }

    private static let encoder: JSONEncoder = {
        let value = JSONEncoder()
        value.outputFormatting = [.sortedKeys]
        return value
    }()

    private func stableID(stream: UUID, order: UInt64, namespace: M3AwayStableIDNamespace) -> UUID {
        // Keep the UUID RFC variant bits and reserve the next six bits for a
        // disjoint purpose namespace. The remaining 56 bits hold event order.
        precondition(order < (UInt64(1) << 56), "A16 stable event order exceeded its namespaced UUID range")
        var streamBytes = stream.uuid
        let prefix = withUnsafeBytes(of: &streamBytes) { Array($0.prefix(8)) }
        var tailValue = ((UInt64(2) << 62) | (namespace.rawValue << 56) | order).bigEndian
        let tail = withUnsafeBytes(of: &tailValue) { Array($0) }
        return UUID(uuid: (
            prefix[0], prefix[1], prefix[2], prefix[3], prefix[4], prefix[5], prefix[6], prefix[7],
            tail[0], tail[1], tail[2], tail[3], tail[4], tail[5], tail[6], tail[7]
        ))
    }
}
