#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Global policy authority, arithmetic and transaction boundaries", .serialized) @MainActor
struct M3NativeGlobalPolicyBoundaryTests {
    typealias Rig = M3NativeGlobalPolicyTests.Rig
    typealias Block = M3NativeGlobalPolicyTests.Block

    @Test("Both authored orders share one original baseline and independent generations", arguments: ["policy-first", "list-first"])
    func composition(_ order: String) throws {
        // A real gap gives the old Ask lineage a legal heads-up opportunity.
        // An adjacent Focus/Rest pair has no before-T reminder window.
        let x = try Rig(blocks: [.init(kind: .focus, start: 540, end: 609), .init(kind: .rest, start: 610, end: 630), .init(kind: .focus, start: 640, end: 660)])
        defer { x.close() }
        try x.at(609, second: 30); x.producer.reconcile()
        #expect(try x.audit().latest.askProfile == M3NativeAskEpisode.profile)
        let original = try x.snapshot(), originalAudit = try x.audit()
        if order == "policy-first" { try x.policy(.automatic); try x.list(.add(.init(bundleIdentifier: "com.example.new", displayName: "New"))) }
        else {
            try x.list(.add(.init(bundleIdentifier: "com.example.new", displayName: "New")))
            let legacy = try x.snapshot()
            try x.f.record(legacy, name: "global-old-list")
            try x.policy(.automatic)
            #expect(try x.snapshot().actionReceipts.filter { legacy.actionReceipts.map(\.operationID).contains($0.operationID) } == legacy.actionReceipts)
            #expect(try x.snapshot().actionEvents.filter { legacy.actionEvents.map(\.eventID).contains($0.eventID) } == legacy.actionEvents)
        }
        let first = try x.audit(), oldPolicy = first.context.policyGeneration, oldList = first.context.settingsGeneration
        let source = try #require(x.front), registration = source.registration
        try x.policy(.askFirst)
        #expect(try x.audit().context.settingsGeneration == oldList && source.registration == registration)
        #expect(try x.audit().context.policyGeneration != oldPolicy)
        let policy = try x.audit().context.policyGeneration
        try x.list(.remove("com.example.new"))
        let after = try x.audit()
        #expect(after.origin == originalAudit.origin && after.context.policyGeneration == policy)
        #expect(after.context.settingsGeneration != oldList && after.context.effectiveProtection?.selectedIDs == [])
        #expect(after.context.effectiveProtection != nil && after.context.effectiveProtection?.mode == .ask)
        #expect(try M3NativeWire.decode(GentleLoopConfiguration.self, x.snapshot().runtime!.configuration).executionPolicy?.mode == .askFirst)
        #expect(try x.snapshot().planDocuments == original.planDocuments)
        let roots = try x.snapshot().actionEvents.filter { $0.kind == M3NativeWire.commitKind }.map { try M3NativeWire.decode(M3NativeSessionCommit.self, $0.payload!) }
        let baselines = roots.compactMap { frame -> Data? in
            switch frame.command.operation { case let .executionPolicy(change): change.baselineConfiguration; case let .protectedSettings(change): change.baselineConfiguration; default: nil }
        }
        #expect(baselines == [original.runtime!.configuration])
        try x.policy(.automatic); try x.list(.add(.init(bundleIdentifier: "com.example.again", displayName: "Again")))
        try x.at(610); x.producer.reconcile()
        #expect(x.producer.state == .ready && x.scheduler.activeCount == 1)
        #expect(try M3NativeAskEpisode.current(x.snapshot())?.kind == .rest)
        try x.readers("composition-" + order)
    }

    @Test("Current bound and temporary Rest survive mode changes; C/U and Focus Now stay canonical", arguments: ["bound-U", "bound-focus", "temporary-U"])
    func rest(_ kind: String) throws {
        let x = try Rig(); defer { x.close() }; try x.policy(.automatic)
        if kind.hasPrefix("bound") { try x.at(610); x.producer.reconcile() }
        else { try x.at(610); x.producer.reconcile(); try x.at(630); x.producer.reconcile(); try x.at(635)
            let version = try x.producer.executionPolicyVersion()
            try x.producer.manual(.manualRest, expectedSettingsGeneration: version.settingsGeneration, expectedPolicyGeneration: version.policyGeneration)
        }
        let initial = try #require(M3NativeAskEpisode.current(x.snapshot())), first = try #require(try x.producer.askRestControls())
        try x.producer.restAction(.extend(token: first.token, seconds: kind.hasPrefix("bound") ? 300 : 60))
        let progress = try #require(try x.audit().restNumbers(for: initial.executionID)), before = try x.snapshot()
        let modeChange = try x.policy(.askFirst)
        #expect(M3NativeAskEpisode.current(modeChange.snapshot) == initial && modeChange.snapshot.actualIntervals == before.actualIntervals)
        #expect(try x.audit().restNumbers(for: initial.executionID) == progress)
        #expect(throws: M3NativeSessionError.expiredCommand) { try x.producer.restAction(.extend(token: first.token, seconds: 60)) }
        #expect(x.f.owner.unacknowledgedCommand == nil); x.producer.reconcile()
        if kind == "bound-focus" {
            try x.at(611); let controls = try #require(try x.producer.askRestControls())
            try x.producer.restAction(.focusNow(token: controls.token))
            #expect(try M3NativeAskEpisode.current(x.snapshot())?.kind == .focus)
            #expect(try M3NativeAskEpisode.current(x.snapshot())?.executionID != initial.executionID)
        } else {
            if kind == "bound-U" {
                for _ in 0..<2 { let controls = try #require(try x.producer.askRestControls()); try x.producer.restAction(.extend(token: controls.token, seconds: 300)) }
                #expect(try x.producer.askRestControls()?.availableSeconds.isEmpty == true)
                try x.at(645)
            } else { try x.at(641) }
            x.producer.reconcile()
            let current = try #require(M3NativeAskEpisode.current(x.snapshot()))
            #expect(current.kind == .focus && current.startedAt == x.f.clock.now && current.executionID != initial.executionID)
            #expect(try M3NativeReceiptAuthority.plans(x.snapshot(), keepingLocks: false) == M3NativeReceiptAuthority.plans(before, keepingLocks: false))
        }
        #expect(x.producer.state == .ready && x.scheduler.activeCount == 1)
        try x.readers("rest-" + kind)
    }

    @Test("Re-protected preserved Pending remains Ask and retains one suppression/no-response winner", arguments: ["start", "no-response", "suppression"])
    func reprotected(_ outcome: String) throws {
        let x = try Rig(protected: true, bundle: "com.example.other"); defer { x.close() }
        try x.at(610); x.producer.reconcile(); let pending = try x.pending()
        try x.at(611); try x.policy(.automatic)
        let source = try #require(x.front)
        source.emitForTesting(bundleIdentifier: "com.example.protected", reading: x.f.clock.read()); x.producer.sourceDidChange()
        #expect(try x.pending().generationID == pending.generationID && x.audit().context.protection?.episode?.asking == false)
        if outcome != "suppression" {
            try x.at(612); source.emitForTesting(bundleIdentifier: "com.example.other", reading: x.f.clock.read()); x.producer.sourceDidChange()
            try x.at(612, second: 5); x.producer.reconcile()
            #expect(try x.pending().generationID == pending.generationID && x.pending().status == .awaitingDecision)
            #expect(try M3NativeAskEpisode.current(x.snapshot())?.kind == .focus)
            if outcome == "start" { try x.producer.action(.start(#require(try x.f.owner.pendingToken()))) }
        }
        if outcome != "start" { try x.at(640); x.producer.reconcile() }
        #expect(x.producer.state == .ready)
        let snapshot = try x.snapshot()
        if outcome == "suppression" {
            #expect(try M3ProtectedRestOutcomeEvent.all(in: snapshot.actionEvents).map { $0.1.kind } == [.suppressedByProtectedApp])
            #expect(try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).isEmpty)
        } else { #expect(try M3AskFirstOutcomeEvent.all(in: snapshot.actionEvents).filter { $0.1.generationID == pending.generationID }.map { $0.1.kind } == [outcome == "start" ? .started : .missedNoResponse]) }
        try x.readers("reprotected-" + outcome)
    }

    @Test("Sealed administrative save during queued Away/unproved does not grant proof or wake", arguments: ["away", "unproved", "replacement", "source-unavailable"])
    func administrative(_ state: String) throws {
        let x = try Rig(protected: state == "source-unavailable", bundle: "com.example.other")
        defer { x.close() }
        if state == "source-unavailable" {
            x.front?.emitForTesting(bundleIdentifier: nil, reading: x.f.clock.read()); x.producer.sourceDidChange()
        }
        if state != "source-unavailable" {
            try x.at(610); x.producer.reconcile(); try x.at(611)
            x.life.emitForTesting(added: state == "away" ? [.locked] : [], interactivity: .unproved, reading: x.f.clock.read())
            if state == "replacement" { try x.at(612); x.life.emitForTesting(interactivity: .confirmed, reading: x.f.clock.read()) }
        }
        let count = GlobalPolicySaveCount(), observer = count.observe(x.f.repository.storeURL)
        let value = try x.policy(.automatic)
        NotificationCenter.default.removeObserver(observer)
        #expect(count.count == 1 && value.receipt?.effects.executionPolicy != nil)
        if state != "replacement" { #expect(value.proof == nil && x.producer.nextWake == nil && x.scheduler.activeCount == 0) }
        if state == "away" { #expect(value.lifecycleState?.mode == .away && M3NativeAskEpisode.current(value.snapshot)?.kind == .away) }
        if state == "unproved" { #expect(value.lifecycleState?.mode == .unproved && value.snapshot.runtime?.activeExecutionID == nil) }
        #expect(try M3AskFirstOutcomeEvent.all(in: value.snapshot.actionEvents).isEmpty)
        #expect(x.f.owner.unacknowledgedCommand == nil)
        try x.readers("administrative-" + state)
    }

    @Test("Affected policy children roll back physically; exact frozen retry and durable ACK preserve later source facts", arguments: ["policy", "lifecycle", "protected"])
    func rollback(_ kind: String) throws {
        let x = try Rig(protected: kind == "protected"); defer { x.close() }
        if kind == "lifecycle" {
            try x.at(610); x.producer.reconcile(); try x.at(611)
            x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: x.f.clock.read())
        } else if kind == "protected" { try x.at(610); x.producer.reconcile(); try x.at(611) }
        let before = try x.snapshot(), bytes = try x.f.bytes(), audit = try x.audit()
        x.f.repository.failNativeSessionForTesting(.beforeMutation)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try x.producer.changeExecutionPolicy(x.draft(.automatic)) }
        let command = try #require(x.f.owner.unacknowledgedCommand)
        let derived = try M3NativeReceiptAuthority.derive(command, origin: audit.origin, before: before, prior: audit.latest, context: audit.context)
        try x.f.recordPreservation(before, bytes: bytes, name: "global-rollback-initial-" + kind, command: command)
        for step in try #require(derived.batch).steps {
            x.f.repository.failNativeSessionForTesting(.afterOwnedChild(step.operationID))
            #expect(throws: M3NativeSessionError.injectedFailure) { _ = try x.f.owner.retry() }
            #expect(x.f.owner.unacknowledgedCommand == command)
            try x.f.recordPreservation(before, bytes: bytes, name: "global-rollback-" + kind + "-" + step.operationID.uuidString, command: command)
        }
        x.f.repository.failNativeSessionForTesting(.beforeSave)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try x.f.owner.retry() }
        try x.f.recordPreservation(before, bytes: bytes, name: "global-rollback-before-save-" + kind, command: command)
        let saves = GlobalPolicySaveCount(), observer = saves.observe(x.f.repository.storeURL)
        x.f.repository.failNativeSessionForTesting(.afterCommit)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try x.f.owner.retry() }
        NotificationCenter.default.removeObserver(observer); #expect(saves.count == 1)
        let committed = try x.snapshot(), committedBytes = try x.f.bytes()
        let reading = x.f.clock.read()
        let later = ClockReading(wallTime: reading.wallTime.addingTimeInterval(1), continuousTime: .init(scopeID: reading.continuousTime.scopeID, seconds: reading.continuousTime.seconds + 1))
        x.life.emitForTesting(interactivity: .unproved, reading: later)
        x.front?.emitForTesting(bundleIdentifier: "com.example.other", reading: later)
        let life = x.life.queuedFactsForTesting, front = x.front?.queuedFactsForTesting
        x.f.clock.now = later.wallTime; x.f.clock.seconds = later.continuousTime.seconds
        let ack = try x.f.owner.retry()
        #expect(ack.receipt == derived.receipt && ack.proof == nil && x.f.owner.unacknowledgedCommand == nil)
        #expect(x.life.queuedFactsForTesting == Array(life.dropFirst(command.lifecycleRequest?.facts.count ?? 0)))
        if let front { #expect(x.front?.queuedFactsForTesting == Array(front.dropFirst(command.frontmostRequest?.facts.count ?? 0))) }
        try x.f.recordPreservation(committed, bytes: committedBytes, name: "global-lost-ACK-" + kind, command: command)
        try M3NativeWire.encode(life).write(to: x.f.scope.directory.appending(path: "global-life-before-ACK.json"))
        try M3NativeWire.encode(x.life.queuedFactsForTesting).write(to: x.f.scope.directory.appending(path: "global-life-after-ACK.json"))
        if let front { try M3NativeWire.encode(front).write(to: x.f.scope.directory.appending(path: "global-front-before-ACK.json")); try M3NativeWire.encode(x.front!.queuedFactsForTesting).write(to: x.f.scope.directory.appending(path: "global-front-after-ACK.json")) }
        try x.readers("lost-ACK-" + kind)
    }

    @Test("Tracking end and exact H close only; fresh H+1 refuses before root and preserves historical open Actual", arguments: ["tracking", "H", "H+1"])
    func terminal(_ cut: String) throws {
        let x = try Rig(); defer { x.close() }; try x.policy(.automatic)
        let before = try x.snapshot(), bytes = try x.f.bytes(), generation = try x.audit().context.policyGeneration, count = GlobalPolicySaveCount(), observer = count.observe(x.f.repository.storeURL)
        defer { NotificationCenter.default.removeObserver(observer) }
        let next = cut == "tracking" ? try SelectedDayPlanTime.instant(on: x.f.first, minute: 1020, in: x.f.zone) : try x.audit().origin.coverage.endsAt.addingTimeInterval(cut == "H+1" ? 1 : 0)
        x.f.clock.seconds += next.timeIntervalSince(x.f.clock.now); x.f.clock.now = next
        #expect(throws: M3NativeSessionError.missingCoverage) { _ = try x.producer.changeExecutionPolicy(x.draft(.askFirst)) }
        #expect(x.producer.state == .needsCoverage && x.producer.nextWake == nil && x.scheduler.activeCount == 0 && x.f.owner.unacknowledgedCommand == nil)
        let final = try x.snapshot()
        #expect(try (final.runtime?.configuration == before.runtime?.configuration && x.audit().context.policyGeneration == generation))
        if cut == "H+1" {
            #expect(count.count == 0 && final == before)
            try x.f.recordPreservation(before, bytes: bytes, name: "global-Hplus1-open-diagnostic")
        } else { #expect(final.runtime?.activeExecutionID == nil && count.count == 1) }
        #expect(try x.audit().receipts.values.filter { $0.effects.executionPolicy != nil }.count == 1)
        try x.readers("terminal-" + cut)
    }

    @Test("Unsealed writer and old raw episodes cannot escape global adoption", arguments: ["issuer", "raw-ask", "raw-auto", "raw-actual", "ordinary"])
    func refusal(_ kind: String) throws {
        let x = try Rig(prepareIntent: kind != "issuer"); defer { x.close() }
        if kind != "issuer" { try x.policy(.automatic) }
        let before = try x.snapshot(), bytes = try x.f.bytes()
        if kind == "issuer" { #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try x.producer.changeExecutionPolicy(x.draft(.automatic)) } }
        else if kind == "ordinary" { var config = try M3NativeWire.decode(GentleLoopConfiguration.self, before.runtime!.configuration); config.executionPolicy = nil
            #expect(throws: M3NativeSessionError.unsupportedMutation) { try M3GentleLoopConfigurationStore(repository: x.f.repository).save(config) }
        } else {
            let audit = try x.audit(), binding = try x.f.admission.bindNativeSession(repository: x.f.repository)
            let operation: M3NativeSessionOperation = kind == "raw-ask" ? .askEpisode(.reconcile) : kind == "raw-auto" ? .automaticEpisode(.reconcile) : .actual(.manualRest)
            let request = try x.life.freeze(includeFacts: false)
            let command = try M3NativeSessionCommand(operationID: UUID(), operation: operation, binding: binding, reading: x.f.clock.read(), snapshot: before, audit: audit, lifecycleRequest: request)
            #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try x.f.repository.applyNativeSession(command, binding: binding, currentReading: command.reading, lifecycleAdmission: x.life.admission(for: request)) }
        }
        try x.f.recordPreservation(before, bytes: bytes, name: "global-refusal-" + kind)
        try x.readers("refusal-" + kind)
    }

    /// R2-F1: the session starts before the Workday, so the Workday entry is
    /// still owed when the first global policy is saved. The
    /// entry settles under the pre-change (legacy/protected Ask) authority,
    /// then the policy child is applied, in one outer save; the owner and the
    /// producer must not be left wedged. "control" reconciles the entry first.
    @Test("First adoption at an unsettled Workday entry settles pre-change Ask before the policy child",
          arguments: ["auto", "ask", "control-auto", "protected-auto", "protected-ask", "protected-control-auto"])
    func adoptionAtWorkdayEntry(_ variant: String) throws {
        let protected = variant.hasPrefix("protected"), control = variant.contains("control")
        let x = try Rig(protected: protected, bundle: "com.example.other", startMinute: 500); defer { x.close() }
        #expect(try M3NativeAskEpisode.current(x.snapshot()) == nil)
        try x.at(545)
        if control { x.producer.reconcile(); #expect(try x.pending().status == .awaitingDecision) }
        let before = try x.snapshot(), beforePending = try M3NativeAskEpisode.pending(before)
        #expect(control == (beforePending != nil))
        let mode: SelectedDayPlanStartPolicy = variant.hasSuffix("ask") ? .askFirst : .automatic
        let count = GlobalPolicySaveCount(), observer = count.observe(x.f.repository.storeURL)
        var published: M3NativeSessionOwner.Publication?, failure: (any Error)?
        do { published = try x.policy(mode) } catch { failure = error }
        NotificationCenter.default.removeObserver(observer)
        #expect(failure == nil, "save failed: \(failure.map { String(describing: $0) } ?? "")")
        #expect(x.f.owner.unacknowledgedCommand == nil)
        #expect(x.producer.state != .blocked)
        let value = try #require(published)
        #expect(count.count == 1)
        #expect(try x.audit().context.globalPolicy?.mode == mode)
        #expect(try M3NativeWire.decode(GentleLoopConfiguration.self, x.snapshot().runtime!.configuration).executionPolicy?.mode == mode)
        let pending = try x.pending()
        #expect(pending.status == .awaitingDecision)
        if let beforePending { #expect(pending == beforePending) }
        else {
            // Created by the pre-change B02 entry in this save, on a prefix
            // the policy child was then prepared against.
            let entry = try SelectedDayPlanTime.instant(on: x.f.first, minute: 540, in: x.f.zone)
            let occurrence = try #require(value.snapshot.plannedOccurrences.first { $0.occurrenceID == pending.occurrenceID })
            #expect(occurrence.kind == .focus && occurrence.startsAt == entry && pending.createdAt == x.f.clock.now)
            let child = try #require(value.receipt?.effects.executionPolicy?.child)
            #expect(child.expectedSessionRevision > before.runtime!.sessionRevision)
        }
        x.producer.reconcile()
        #expect(x.producer.state != .blocked && x.f.owner.unacknowledgedCommand == nil)
        #expect(try x.pending() == pending)
        try x.readers("entry-adoption-" + variant)
    }

    /// R2-F1 N1: an already-global lineage whose day-1 Focus is still open
    /// first reconciles on day 2. `globalDayBoundary` derives a predecessor-only
    /// B02 child; the repository must apply it with that same intent.
    /// R2-F2: afterwards the lineage is terminal
    /// at its first tracked Workday end and never enters the day-2 Workday.
    @Test("Global lineage B02 with an open predecessor applies predecessor-only without wedging", arguments: ["ask-day2", "auto-day2"])
    func globalPredecessorBoundary(_ variant: String) throws {
        let x = try Rig(bundle: "com.example.other"); defer { x.close() }
        try x.policy(variant.hasPrefix("ask") ? .askFirst : .automatic)
        #expect(try M3NativeAskEpisode.current(x.snapshot())?.kind == .focus)
        let next = try SelectedDayPlanTime.instant(on: x.f.second, minute: 545, in: x.f.zone)
        x.f.clock.seconds += next.timeIntervalSince(x.f.clock.now); x.f.clock.now = next
        x.producer.reconcile()
        #expect(x.producer.state != .blocked && x.producer.state != .stopped)
        #expect(x.f.owner.unacknowledgedCommand == nil)
        // Ask closes the day-1 predecessor at its tracked Workday end; Auto
        // closes it at the missed edge. Neither then enters the day-2 Workday.
        let dayEnd = try SelectedDayPlanTime.instant(on: x.f.first, minute: 1020, in: x.f.zone)
        #expect(try x.snapshot().actualIntervals.allSatisfy { $0.endedAt != nil })
        if variant.hasPrefix("ask") { #expect(try x.snapshot().actualIntervals.contains { $0.endedAt == dayEnd }) }
        try requireGlobalTerminal(x, "predecessor-" + variant)
        try x.readers("global-b02-" + variant)
    }

    /// R2-F2 ("no day re-entry or
    /// coverage extension"): once a global lineage reaches its first tracked
    /// Workday end it is terminal. The day-2 state is the same whether day 1
    /// closed on time, an idle reconcile ran in the gap, a policy save was
    /// refused in the gap, or day 1 was still open when day 2 began.
    @Test("Global lineage never enters a second Workday; day-2 state is independent of gap activity",
          arguments: ["ask", "auto", "protected-ask", "protected-auto"])
    func globalTrackingEndIsTerminal(_ variant: String) throws {
        var summaries: [String: GlobalTerminalSummary] = [:]
        for path in ["closed", "closed-quiet", "gap-save", "gap-save-quiet", "unclosed"] {
            let x = try Rig(protected: variant.hasPrefix("protected"), bundle: "com.example.other"); defer { x.close() }
            let mode: SelectedDayPlanStartPolicy = variant.hasSuffix("ask") ? .askFirst : .automatic
            try x.policy(mode)
            let generation = try x.audit().context.policyGeneration
            for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
            if path != "unclosed" {
                try x.at(1020); x.producer.reconcile()
                // Day-1 tracking end is the terminal state the save refusal produces.
                #expect(x.producer.state == .needsCoverage, "\(path) day-1 end state \(x.producer.state)")
                #expect(x.producer.nextWake == nil && x.scheduler.activeCount == 0)
                #expect(try x.snapshot().runtime?.activeExecutionID == nil)
            }
            if path.hasPrefix("gap-save") {
                try x.at(1200)
                #expect(throws: M3NativeSessionError.missingCoverage) { _ = try x.producer.changeExecutionPolicy(x.draft(mode == .askFirst ? .automatic : .askFirst)) }
                #expect(x.producer.state == .needsCoverage && x.f.owner.unacknowledgedCommand == nil)
            }
            if path.hasSuffix("quiet") {
                try x.at(1200, second: 30); x.producer.reconcile()
                try at2(x, 539); x.producer.reconcile()
            }
            // Day-2 Workday entry (09:00) and its first Ask/Auto occurrence.
            for minute in [545, 615] {
                try at2(x, minute); x.producer.reconcile()
                // Any other trigger of an ordinary global reconcile (a relaunched
                // producer, another owner path) must not re-enter the day either.
                _ = try x.f.owner.reconcileGlobalEpisode()
                x.producer.reconcile()
            }
            #expect(try x.audit().context.policyGeneration == generation)
            #expect(try M3NativeWire.decode(GentleLoopConfiguration.self, x.snapshot().runtime!.configuration).executionPolicy?.mode == mode)
            summaries[path] = try requireGlobalTerminal(x, variant + "-" + path)
            try x.readers("terminal-day2-" + variant + "-" + path)
        }
        let reference = try #require(summaries["closed"])
        for (path, summary) in summaries.sorted(by: { $0.key < $1.key }) {
            #expect(summary == reference, "\(variant): \(path) differs from closed:\n\(summary)\nvs\n\(reference)")
        }
    }

    /// R2-F2-N1 (option A): lifecycle facts after saved global tracking end
    /// are recorded, but never open an Actual on a later Workday. Paths:
    /// overnight lock after day-1 end (owner or attached producer), a lock that
    /// spans day-1 end (the same command records that end), and an unproved
    /// return followed by a confirmed fact (current-time gap).
    @Test("Lifecycle facts after global tracking end never open a later Workday",
          arguments: ["ask", "auto", "protected-ask", "protected-auto"])
    func globalLifecycleAfterTrackingEnd(_ variant: String) throws {
        var delivered: [String: String] = [:]
        for path in ["owner-after-end", "producer-after-end", "owner-across-end", "producer-across-end", "owner-unproved"] {
            let x = try Rig(protected: variant.hasPrefix("protected"), bundle: "com.example.other"); defer { x.close() }
            let name = variant + "-" + path, viaOwner = path.hasPrefix("owner")
            func deliver() throws {
                if viaOwner { _ = try x.f.owner.receiveLifecycle() } else { x.producer.sourceDidChange() }
            }
            try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
            for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
            let across = path.hasSuffix("across-end")
            if across { try x.at(990); x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: x.f.clock.read()); try deliver() }
            try x.at(1020); x.producer.reconcile()
            if !across {
                #expect(x.producer.state == .needsCoverage, "\(name): day-1 end \(x.producer.state)")
                try x.at(1320); x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: x.f.clock.read()); try deliver()
            }
            try at2(x, 570)
            if path == "owner-unproved" {
                x.life.emitForTesting(removed: [.locked], interactivity: .unproved, reading: x.f.clock.read()); try deliver()
                try at2(x, 600); x.life.emitForTesting(interactivity: .confirmed, reading: x.f.clock.read()); try deliver()
            } else {
                x.life.emitForTesting(removed: [.locked], interactivity: .confirmed, reading: x.f.clock.read()); try deliver()
            }
            if viaOwner {
                // Accepted and recorded, not refused: the lifecycle chain stays current.
                #expect(x.life.queuedFactsForTesting.isEmpty, "\(name): facts left queued")
                #expect(try x.audit().latest.lifecycleState?.mode == .interactive, "\(name): lifecycle not recorded")
            }
            x.producer.reconcile()
            try at2(x, 615); x.producer.reconcile()
            try requireGlobalTerminal(x, name)
            delivered[path] = try deliverySummary(x, receipts: true)
            try x.readers("lifecycle-day2-" + name)
        }
        // R2-F2-C3: the delivery path never changes the recorded history.
        for shape in ["after-end", "across-end"] {
            #expect(delivered["producer-" + shape] == delivered["owner-" + shape], "\(variant) \(shape): producer delivery differs from owner\n producer \(delivered["producer-" + shape] ?? "-")\n owner    \(delivered["owner-" + shape] ?? "-")")
        }
    }

    /// R2-F2-F1: the tracking end is structural (fixed at adoption), so day 1
    /// ends even when no pre-existing Actual is crossed or closed exactly at
    /// its end. X1: lock/sleep at 16:30 delivered on day 2. X2: a fresh Away
    /// opened and closed at day end inside one command, then a day-2 unlock.
    /// X3: unproved (no Actual) through day end, first confirmed fact on day 2.
    @Test("Day 1 ends without a recorded closure; day 2 never opens",
          arguments: ["ask", "auto", "protected-ask", "protected-auto"])
    func globalUntrackedDayEnd(_ variant: String) throws {
        var delivered: [String: String] = [:]
        for path in ["x1-owner", "x1-producer", "x2-owner", "x2-producer", "x3-owner", "x3-producer"] {
            let x = try Rig(protected: variant.hasPrefix("protected"), bundle: "com.example.other"); defer { x.close() }
            let name = variant + "-" + path, viaOwner = path.hasSuffix("owner")
            func deliver() throws {
                if viaOwner { _ = try x.f.owner.receiveLifecycle() } else { x.producer.sourceDidChange() }
            }
            try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
            let dayEnd = try SelectedDayPlanTime.instant(on: x.f.first, minute: 1020, in: x.f.zone)
            #expect(try x.audit().context.globalTrackingEnd == dayEnd, "\(name): end not fixed at adoption")
            for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
            switch path.prefix(2) {
            case "x1":
                try x.at(990); x.life.emitForTesting(added: [.locked, .machineSleeping], interactivity: .unproved, reading: x.f.clock.read())
                try at2(x, 570); try deliver()
                try at2(x, 575); x.life.emitForTesting(removed: [.locked, .machineSleeping], interactivity: .confirmed, reading: x.f.clock.read()); try deliver()
            case "x2":
                try x.at(900); x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: x.f.clock.read()); try deliver()
                try x.at(930); x.life.emitForTesting(removed: [.locked], interactivity: .unproved, reading: x.f.clock.read()); try deliver()
                try x.at(990); x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: x.f.clock.read())
                try x.at(1005); x.life.emitForTesting(added: [.displaySleeping], interactivity: .unproved, reading: x.f.clock.read())
                try at2(x, 570); try deliver()
                try at2(x, 600); x.life.emitForTesting(removed: [.displaySleeping, .locked], interactivity: .confirmed, reading: x.f.clock.read()); try deliver()
            default:
                try x.at(900); x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: x.f.clock.read()); try deliver()
                try x.at(930); x.life.emitForTesting(removed: [.locked], interactivity: .unproved, reading: x.f.clock.read()); try deliver()
                try x.at(1020); x.producer.reconcile()
                // R2-F2-C: the 17:00 reconcile alone reaches the terminal state,
                // before any day-2 event, although the lineage is still unproved.
                #expect(x.producer.state == .needsCoverage, "\(name): 17:00 state \(x.producer.state)")
                #expect(x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name): 17:00 wake installed")
                #expect(x.f.owner.unacknowledgedCommand == nil, "\(name): 17:00 frozen command")
                try at2(x, 570); x.life.emitForTesting(interactivity: .confirmed, reading: x.f.clock.read()); try deliver()
            }
            if viaOwner {
                #expect(x.life.queuedFactsForTesting.isEmpty, "\(name): facts left queued")
                #expect(try x.audit().latest.lifecycleState?.mode == .interactive, "\(name): lifecycle not recorded")
            }
            x.producer.reconcile()
            try at2(x, 615); x.producer.reconcile()
            #expect(try x.audit().context.globalTrackingEnd == dayEnd, "\(name): end moved")
            try requireGlobalTerminal(x, name)
            // R2-F2-C4 (I1): receipt counts are compared too, except protected
            // X1/X2. There the producer is not yet terminal and delivers through
            // the combined receiveProtectionSources command, while the owner
            // path is receiveLifecycle plus a separate global reconcile: the
            // same history in 2 fewer commits.
            let partitioned = variant.hasPrefix("protected") && (path.hasPrefix("x1") || path.hasPrefix("x2"))
            delivered[path] = try deliverySummary(x, receipts: !partitioned)
            try x.readers("untracked-day2-" + name)
        }
        // R2-F2-C3: day-1 owed lifecycle evidence (X3's unknown interval up to
        // 17:00) is recorded whichever path delivers the day-2 fact.
        for shape in ["x1", "x2", "x3"] {
            #expect(delivered[shape + "-producer"] == delivered[shape + "-owner"], "\(variant) \(shape): producer delivery differs from owner\n producer \(delivered[shape + "-producer"] ?? "-")\n owner    \(delivered[shape + "-owner"] ?? "-")")
        }
    }

    /// R2-F2-C4 (R1): after the sticky terminal, a lifecycle fact delivered
    /// through the producer past the coverage horizon stays inert: no command
    /// is constructed or frozen, the fact stays queued, the producer stays
    /// needsCoverage. Exactly at the horizon the derive still admits the
    /// command (its rule is reading <= coverage.endsAt), so it is recorded.
    @Test("Lifecycle after the terminal past the coverage horizon stays inert",
          arguments: ["ask", "auto", "protected-ask", "protected-auto"])
    func globalLifecycleBeyondCoverageHorizon(_ variant: String) throws {
        for offset in [0, 1, 120] as [TimeInterval] {
            let x = try Rig(protected: variant.hasPrefix("protected"), bundle: "com.example.other"); defer { x.close() }
            let name = "\(variant) horizon+\(Int(offset))s"
            try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
            for minute in [610, 640, 660, 1020] { try x.at(minute); x.producer.reconcile() }
            #expect(x.producer.state == .needsCoverage, "\(name): day-1 end \(x.producer.state)")
            let horizon = try x.audit().origin.coverage.endsAt
            jump(x, to: horizon.addingTimeInterval(offset))
            let bytes = try x.f.bytes(), receipts = try x.snapshot().actionReceipts.count
            x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: x.f.clock.read())
            x.producer.sourceDidChange()
            #expect(x.f.owner.unacknowledgedCommand == nil, "\(name): frozen lifecycle command")
            #expect(x.producer.state == .needsCoverage && x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name): producer \(x.producer.state)")
            if offset == 0 {
                #expect(x.life.queuedFactsForTesting.isEmpty, "\(name): fact not recorded at the horizon")
                #expect(try x.snapshot().actionReceipts.count > receipts, "\(name): no receipt at the horizon")
            } else {
                #expect(try x.f.bytes() == bytes, "\(name): durable state changed past the horizon")
                #expect(x.life.queuedFactsForTesting.count == 1, "\(name): fact consumed past the horizon")
            }
            // Stable: nothing to retry; a further fact and a reconcile stay terminal.
            #expect(throws: M3NativeSessionError.unsupportedMutation, "\(name): retry found a packet") { _ = try x.f.owner.retry() }
            let settled = try x.f.bytes()
            jump(x, to: horizon.addingTimeInterval(offset + 60))
            x.life.emitForTesting(removed: [.locked], interactivity: .unproved, reading: x.f.clock.read())
            x.producer.sourceDidChange(); x.producer.reconcile()
            #expect(x.f.owner.unacknowledgedCommand == nil && x.producer.state == .needsCoverage && x.producer.nextWake == nil, "\(name): not stable \(x.producer.state)")
            #expect(try x.f.bytes() == settled, "\(name): later delivery past the horizon wrote")
            try requireGlobalTerminal(x, "horizon-" + name)
        }
    }

    /// R2-F2-C4 (L1): after the sticky terminal, frontmost-only changes on a
    /// protected lineage (no lifecycle fact) write nothing and freeze nothing,
    /// however often they repeat. The facts stay queued and ride with the next
    /// lifecycle command (.lifecycle freezes frontmost facts too), so the
    /// recorded history equals an owner path that records each change at once.
    @Test("Frontmost-only changes after the terminal write nothing", arguments: ["protected-ask", "protected-auto"])
    func globalFrontmostOnlyAfterTerminal(_ variant: String) throws {
        for (label, minute, day2) in [("17:30", 1050, false), ("20:00", 1200, false), ("day-2 09:30", 570, true)] {
            var delivered: [String: String] = [:]
            for path in ["producer", "owner"] {
                let x = try Rig(protected: true, bundle: "com.example.other"); defer { x.close() }
                let name = "\(variant) \(label) \(path)"
                try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
                for m in [610, 640, 660, 1020] { try x.at(m); x.producer.reconcile() }
                #expect(x.producer.state == .needsCoverage, "\(name): day-1 end \(x.producer.state)")
                if day2 { try at2(x, minute) } else { try x.at(minute) }
                let bytes = try x.f.bytes()
                for bundle in ["com.example.protected", nil, "com.example.other", "com.example.protected"] as [String?] {
                    jump(x, to: x.f.clock.now.addingTimeInterval(10))
                    x.front?.emitForTesting(bundleIdentifier: bundle, reading: x.f.clock.read())
                    if path == "producer" {
                        x.producer.sourceDidChange()
                        #expect(x.f.owner.unacknowledgedCommand == nil && x.producer.state == .needsCoverage
                            && x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name) \(String(describing: bundle)): producer \(x.producer.state)")
                    } else { _ = try x.f.owner.receiveProtectionSources() }
                }
                if path == "producer" { #expect(try x.f.bytes() == bytes, "\(name): frontmost-only change wrote") }
                // The next lifecycle fact carries every queued frontmost fact.
                jump(x, to: x.f.clock.now.addingTimeInterval(60))
                x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: x.f.clock.read())
                if path == "producer" { x.producer.sourceDidChange() } else { _ = try x.f.owner.receiveLifecycle() }
                #expect(x.life.queuedFactsForTesting.isEmpty && x.front?.queuedFactsForTesting.isEmpty == true, "\(name): facts left queued")
                x.producer.reconcile()
                try requireGlobalTerminal(x, "frontmost-" + name)
                // Receipts differ by design: the owner path writes per change.
                delivered[path] = try deliverySummary(x, receipts: false)
            }
            #expect(delivered["producer"] == delivered["owner"], "\(variant) \(label): history differs\n producer \(delivered["producer"] ?? "-")\n owner    \(delivered["owner"] ?? "-")")
        }
    }

    /// R2-F2-C5 (J1): the producer's horizon check reads exactly the horizon
    /// H, but the owner's own reading for the lifecycle command is H + 1 ms.
    /// The owner refuses before constructing or freezing the command (the
    /// derive's own rule, reading <= coverage.endsAt, on the command's
    /// reading), nothing is written, the fact stays queued, and the producer
    /// maps that no-packet refusal to the terminal state, not .blocked. The
    /// owner-direct delivery past the horizon refuses the same way.
    @Test("Lifecycle refused on the owner's own reading past the horizon",
          arguments: ["ask", "auto", "protected-ask", "protected-auto"])
    func globalLifecycleSplitHorizonReading(_ variant: String) throws {
        for path in ["producer", "owner"] {
            let x = try Rig(protected: variant.hasPrefix("protected"), bundle: "com.example.other"); defer { x.close() }
            let name = "\(variant) \(path)"
            try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
            for minute in [610, 640, 660, 1020] { try x.at(minute); x.producer.reconcile() }
            #expect(x.producer.state == .needsCoverage, "\(name): day-1 end \(x.producer.state)")
            let horizon = try x.audit().origin.coverage.endsAt
            jump(x, to: horizon)
            // Producer reads the fixture clock (exactly H); the owner reads H + 1 ms.
            let clock = x.f.clock
            x.f.owner.holdClockForTesting {
                .init(wallTime: clock.now.addingTimeInterval(0.001), continuousTime: .init(scopeID: clock.scope, seconds: clock.seconds + 0.001))
            }
            let bytes = try x.f.bytes()
            x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: x.f.clock.read())
            if path == "producer" { x.producer.sourceDidChange() }
            else { #expect(throws: M3NativeSessionError.missingCoverage, "\(name): owner delivery not refused") { _ = try x.f.owner.receiveLifecycle() } }
            #expect(x.f.owner.unacknowledgedCommand == nil, "\(name): frozen lifecycle command")
            #expect(try x.f.bytes() == bytes, "\(name): durable state changed past the horizon")
            #expect(x.life.queuedFactsForTesting.count == 1, "\(name): fact consumed past the horizon")
            #expect(x.producer.state == .needsCoverage && x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name): producer \(x.producer.state)")
            // Stable: nothing to retry; retry and reconcile stay terminal and write nothing.
            #expect(throws: M3NativeSessionError.unsupportedMutation, "\(name): retry found a packet") { _ = try x.f.owner.retry() }
            x.producer.retry(); x.producer.reconcile()
            #expect(x.f.owner.unacknowledgedCommand == nil && x.producer.state == .needsCoverage && x.producer.nextWake == nil, "\(name): not stable \(x.producer.state)")
            #expect(try x.f.bytes() == bytes, "\(name): retry/reconcile past the horizon wrote")
            #expect(x.life.queuedFactsForTesting.count == 1, "\(name): fact consumed by retry/reconcile")
            x.f.attachClock()
            try requireGlobalTerminal(x, "split-horizon-" + name)
        }
    }

    /// R2-F2-C6 (K1 i): a non-sticky protected lineage asleep past the
    /// horizon sees only a frontmost change. With no lifecycle fact,
    /// receiveProtectionSources issues a global reconcile; the owner refuses
    /// it on its own reading before constructing or freezing it, nothing is
    /// written, the frontmost fact stays queued, and the producer maps that
    /// no-packet refusal to the terminal state. The owed 17:00 end cannot be
    /// recorded past the horizon (pre-existing coverage exhaustion). Exactly
    /// at the horizon the same change still records it.
    @Test("Non-sticky frontmost-only change past the horizon refuses before freezing",
          arguments: ["protected-ask", "protected-auto"])
    func globalFrontmostPastHorizonNonSticky(_ variant: String) throws {
        for (path, offset) in [("producer", 60), ("owner", 60), ("producer", 0)] as [(String, TimeInterval)] {
            let x = try Rig(protected: true, bundle: "com.example.other"); defer { x.close() }
            let name = "\(variant) \(path) horizon+\(Int(offset))s"
            try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
            for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
            #expect(x.producer.state == .ready, "\(name): fixture must be non-sticky, got \(x.producer.state)")
            let horizon = try x.audit().origin.coverage.endsAt
            jump(x, to: horizon.addingTimeInterval(offset))
            let bytes = try x.f.bytes()
            x.front?.emitForTesting(bundleIdentifier: "com.example.protected", reading: x.f.clock.read())
            if path == "owner" {
                #expect(throws: M3NativeSessionError.missingCoverage, "\(name): owner reconcile not refused") { _ = try x.f.owner.receiveProtectionSources() }
                #expect(try x.f.owner.unacknowledgedCommand == nil && x.f.bytes() == bytes, "\(name): owner refusal froze or wrote")
                x.producer.reconcile()
            } else { x.producer.sourceDidChange() }
            #expect(x.f.owner.unacknowledgedCommand == nil, "\(name): frozen reconcile command")
            #expect(x.producer.state == .needsCoverage && x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name): producer \(x.producer.state)")
            if offset == 0 {
                #expect(try x.f.bytes() != bytes, "\(name): owed end not recorded at the horizon")
                try requireGlobalTerminal(x, "front-past-h-" + name)
                continue
            }
            #expect(try x.f.bytes() == bytes, "\(name): durable state changed past the horizon")
            #expect(x.front?.queuedFactsForTesting.count == 1, "\(name): frontmost fact consumed past the horizon")
            #expect(throws: M3NativeSessionError.unsupportedMutation, "\(name): retry found a packet") { _ = try x.f.owner.retry() }
            x.producer.retry(); x.producer.reconcile()
            #expect(x.f.owner.unacknowledgedCommand == nil && x.producer.state == .needsCoverage && x.producer.nextWake == nil, "\(name): not stable \(x.producer.state)")
            #expect(try x.f.bytes() == bytes && x.front?.queuedFactsForTesting.count == 1, "\(name): retry/reconcile past the horizon wrote or consumed")
            try requireGlobalTerminal(x, "front-past-h-" + name, owedEnd: true)
        }
    }

    /// R2-F2-C6 (K1 ii): processGlobal reads exactly the horizon H, so it
    /// reconciles; the owner's own reading for that reconcile is H + 1 ms.
    /// The owner refuses before constructing or freezing it and the producer
    /// maps the no-packet refusal to the terminal state. The exact-H control
    /// (one clock) still records the owed 17:00 end.
    @Test("Global reconcile refused on the owner's own reading past the horizon",
          arguments: ["ask", "auto", "protected-ask", "protected-auto"])
    func globalReconcileSplitHorizonReading(_ variant: String) throws {
        for path in ["producer", "owner", "exact-H"] {
            let x = try Rig(protected: variant.hasPrefix("protected"), bundle: "com.example.other"); defer { x.close() }
            let name = "\(variant) \(path)"
            try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
            for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
            #expect(x.producer.state == .ready, "\(name): fixture must be non-sticky, got \(x.producer.state)")
            jump(x, to: try x.audit().origin.coverage.endsAt)
            if path != "exact-H" {
                let clock = x.f.clock
                x.f.owner.holdClockForTesting {
                    .init(wallTime: clock.now.addingTimeInterval(0.001), continuousTime: .init(scopeID: clock.scope, seconds: clock.seconds + 0.001))
                }
            }
            let bytes = try x.f.bytes()
            if path == "owner" {
                #expect(throws: M3NativeSessionError.missingCoverage, "\(name): owner reconcile not refused") { _ = try x.f.owner.reconcileGlobalEpisode() }
                #expect(try x.f.owner.unacknowledgedCommand == nil && x.f.bytes() == bytes, "\(name): owner refusal froze or wrote")
            }
            x.producer.reconcile()
            #expect(x.f.owner.unacknowledgedCommand == nil, "\(name): frozen reconcile command")
            #expect(x.producer.state == .needsCoverage && x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name): producer \(x.producer.state)")
            if path == "exact-H" {
                #expect(try x.f.bytes() != bytes, "\(name): owed end not recorded at the horizon")
                try requireGlobalTerminal(x, "reconcile-split-" + name)
                continue
            }
            #expect(try x.f.bytes() == bytes, "\(name): durable state changed past the horizon")
            #expect(throws: M3NativeSessionError.unsupportedMutation, "\(name): retry found a packet") { _ = try x.f.owner.retry() }
            x.producer.retry(); x.producer.reconcile()
            #expect(x.f.owner.unacknowledgedCommand == nil && x.producer.state == .needsCoverage && x.producer.nextWake == nil, "\(name): not stable \(x.producer.state)")
            #expect(try x.f.bytes() == bytes, "\(name): retry/reconcile past the horizon wrote")
            x.f.attachClock()
            try requireGlobalTerminal(x, "reconcile-split-" + name, owedEnd: true)
        }
    }

    /// R2-F2-C6 (K2): asleep through both 17:00 and the horizon, the first
    /// fact is a lifecycle fact on the non-sticky path. The owner refuses it
    /// with no packet and the producer maps that to the terminal state at
    /// once: no external reconcile or retry is needed, no wake is installed.
    /// Exactly at the horizon the fact is still recorded.
    @Test("Non-sticky lifecycle past 17:00 and the horizon is terminal at once",
          arguments: ["ask", "auto", "protected-ask", "protected-auto"])
    func globalLifecyclePastHorizonNonSticky(_ variant: String) throws {
        for offset in [60, 0] as [TimeInterval] {
            let x = try Rig(protected: variant.hasPrefix("protected"), bundle: "com.example.other"); defer { x.close() }
            let name = "\(variant) horizon+\(Int(offset))s"
            try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
            for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
            #expect(x.producer.state == .ready, "\(name): fixture must be non-sticky, got \(x.producer.state)")
            let horizon = try x.audit().origin.coverage.endsAt
            jump(x, to: horizon.addingTimeInterval(offset))
            let bytes = try x.f.bytes()
            x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: x.f.clock.read())
            x.producer.sourceDidChange()
            #expect(x.f.owner.unacknowledgedCommand == nil, "\(name): frozen lifecycle command")
            #expect(x.producer.state == .needsCoverage && x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name): producer \(x.producer.state)")
            if offset == 0 {
                #expect(try x.life.queuedFactsForTesting.isEmpty && x.f.bytes() != bytes, "\(name): fact not recorded at the horizon")
                try requireGlobalTerminal(x, "life-past-h-" + name)
                continue
            }
            #expect(try x.f.bytes() == bytes, "\(name): durable state changed past the horizon")
            #expect(x.life.queuedFactsForTesting.count == 1, "\(name): fact consumed past the horizon")
            jump(x, to: horizon.addingTimeInterval(offset + 60))
            x.life.emitForTesting(removed: [.locked], interactivity: .unproved, reading: x.f.clock.read())
            x.producer.sourceDidChange()
            #expect(x.f.owner.unacknowledgedCommand == nil && x.producer.state == .needsCoverage && x.producer.nextWake == nil, "\(name): second fact \(x.producer.state)")
            #expect(try x.f.bytes() == bytes && x.life.queuedFactsForTesting.count == 2, "\(name): second fact wrote or was consumed")
            #expect(throws: M3NativeSessionError.unsupportedMutation, "\(name): retry found a packet") { _ = try x.f.owner.retry() }
            x.producer.retry(); x.producer.reconcile()
            #expect(x.f.owner.unacknowledgedCommand == nil && x.producer.state == .needsCoverage && x.producer.nextWake == nil, "\(name): not stable \(x.producer.state)")
            #expect(try x.f.bytes() == bytes && x.life.queuedFactsForTesting.count == 2, "\(name): retry/reconcile past the horizon wrote or consumed")
            try requireGlobalTerminal(x, "life-past-h-" + name, owedEnd: true)
        }
    }

    /// R2-F2-C6 (K1, reconcileDueGlobal): processGlobal's first reconcile
    /// and its observation read inside the horizon (the observation exactly
    /// at H, so the owed 17:00 boundary is due), but the owner's reading for
    /// the due reconcile is H + 1 ms. The owner refuses before freezing and
    /// the producer maps the no-packet refusal to the terminal state. The
    /// owner's reads in one processGlobal pass are, in order: reconcile,
    /// its publish, observation, then the due reconcile.
    @Test("Due global reconcile refused on the owner's own reading past the horizon", arguments: ["ask", "protected-ask"])
    func globalDueReconcileSplitHorizonReading(_ variant: String) throws {
        let x = try Rig(protected: variant.hasPrefix("protected"), bundle: "com.example.other"); defer { x.close() }
        try x.policy(.askFirst)
        for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
        try x.at(700)
        #expect(x.producer.state == .ready, "\(variant): fixture must be non-sticky, got \(x.producer.state)")
        let horizon = try x.audit().origin.coverage.endsAt, clock = x.f.clock, base = clock.now
        var reads = 0
        x.f.owner.holdClockForTesting {
            reads += 1
            let at = reads <= 2 ? base : reads == 3 ? horizon : horizon.addingTimeInterval(0.001)
            return .init(wallTime: at, continuousTime: .init(scopeID: clock.scope, seconds: clock.seconds + at.timeIntervalSince(base)))
        }
        let bytes = try x.f.bytes()
        x.producer.reconcile()
        #expect(reads >= 4, "\(variant): the due reconcile was not reached (\(reads) owner reads)")
        #expect(x.f.owner.unacknowledgedCommand == nil, "\(variant): frozen reconcile command")
        #expect(try x.f.bytes() == bytes, "\(variant): durable state changed past the horizon")
        #expect(x.producer.state == .needsCoverage && x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(variant): producer \(x.producer.state)")
        #expect(throws: M3NativeSessionError.unsupportedMutation, "\(variant): retry found a packet") { _ = try x.f.owner.retry() }
        x.producer.retry(); x.producer.reconcile()
        #expect(x.f.owner.unacknowledgedCommand == nil && x.producer.state == .needsCoverage && x.producer.nextWake == nil, "\(variant): not stable \(x.producer.state)")
        #expect(try x.f.bytes() == bytes, "\(variant): retry/reconcile past the horizon wrote")
        x.f.attachClock()
        try requireGlobalTerminal(x, "due-split-" + variant, owedEnd: true)
    }

    /// R2-F2-C7 (L1): the owner's forward observation in processGlobal
    /// samples the clock again. Counted owner clock, reads 1–2 (reconcile and
    /// its publish) inside coverage at 11:40, then:
    /// - `observe`: read 3 (the first observation) is H + 1 ms. The otherwise
    ///   valid observation past H is the terminal state, not .blocked.
    /// - `due`: reads 3–5 (observation, due reconcile, its publish) are H and
    ///   read 6+ is H + 1 ms. The due reconcile records the owed end and is
    ///   terminal; the producer returns at once, before any further owner
    ///   read (exactly 5).
    /// - `exact-H`: read 3+ is H; exactly H stays admitted (control).
    /// - `scope`, `continuous`, `lease`, `front`: read 3 is H + 1 ms and also
    ///   carries a genuine failure (foreign continuous scope, continuous-time
    ///   regression, lifecycle lease revoked during the read, frontmost lease
    ///   revoked during the read). These still block (controls).
    @Test("Forward observation past the horizon is terminal; a terminal due publication returns at once",
          arguments: ["ask", "protected-ask", "auto", "protected-auto"])
    func globalObservationPastHorizon(_ variant: String) throws {
        var sequences = ["observe", "due", "exact-H", "scope", "continuous", "lease"]
        if variant.hasPrefix("protected") { sequences.append("front") }
        for sequence in sequences {
            let x = try Rig(protected: variant.hasPrefix("protected"), bundle: "com.example.other"); defer { x.close() }
            let name = "\(variant) \(sequence)"
            try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
            for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
            try x.at(700)
            #expect(x.producer.state == .ready, "\(name): fixture must be non-sticky, got \(x.producer.state)")
            let horizon = try x.audit().origin.coverage.endsAt, clock = x.f.clock, base = clock.now
            let life = x.life, front = x.front
            var reads = 0
            x.f.owner.holdClockForTesting {
                reads += 1
                let at: Date
                switch sequence {
                case "due": at = reads <= 2 ? base : reads <= 5 ? horizon : horizon.addingTimeInterval(0.001)
                case "exact-H": at = reads <= 2 ? base : horizon
                default: at = reads <= 2 ? base : horizon.addingTimeInterval(0.001)
                }
                var scope = clock.scope, seconds = clock.seconds + at.timeIntervalSince(base)
                if reads == 3 {
                    switch sequence {
                    case "scope": scope = UUID()
                    case "continuous": seconds = 0
                    case "lease": life.revokeForTesting()
                    case "front": front?.revokeForTesting()
                    default: break
                    }
                }
                return .init(wallTime: at, continuousTime: .init(scopeID: scope, seconds: seconds))
            }
            let bytes = try x.f.bytes()
            x.producer.reconcile()
            #expect(x.f.owner.unacknowledgedCommand == nil, "\(name): frozen command")
            #expect(x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name): wake installed")
            #expect(throws: M3NativeSessionError.unsupportedMutation, "\(name): retry found a packet") { _ = try x.f.owner.retry() }
            switch sequence {
            case "observe":
                #expect(reads == 3, "\(name): \(reads) owner reads")
                #expect(x.producer.state == .needsCoverage, "\(name): producer \(x.producer.state)")
                #expect(try x.f.bytes() == bytes, "\(name): durable state changed past the horizon")
            case "due", "exact-H":
                if sequence == "due" { #expect(reads == 5, "\(name): observed again after a terminal due publication (\(reads) owner reads)") }
                #expect(x.producer.state == .needsCoverage, "\(name): producer \(x.producer.state)")
                #expect(try x.f.bytes() != bytes, "\(name): owed end not recorded at the horizon")
            default:
                #expect(reads == 3, "\(name): \(reads) owner reads")
                #expect(x.producer.state == .blocked, "\(name): genuine failure did not block, got \(x.producer.state)")
                #expect(try x.f.bytes() == bytes, "\(name): genuine failure wrote")
                continue
            }
            let terminal = try x.f.bytes()
            x.producer.retry(); x.producer.reconcile()
            #expect(x.f.owner.unacknowledgedCommand == nil && x.producer.state == .needsCoverage && x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name): not stable \(x.producer.state)")
            #expect(try x.f.bytes() == terminal, "\(name): retry/reconcile past the horizon wrote")
            x.f.attachClock()
            try requireGlobalTerminal(x, "observe-past-h-" + name, owedEnd: sequence == "observe")
        }
    }

    /// K9: a fresh global heads-up whose owner reading has left the reminder
    /// window is refused before a command is reserved or frozen. The producer
    /// observed the reminder as eligible at 609:57 (heads-up 609, Rest starts
    /// 610); only the owner's `claimHeadsUp` reading is moved:
    /// - `late10m` (619:57), `edge` (exactly the 610 start, the window's open
    ///   end) and `1730` (day-1 17:30, after the tracking end, before H): the
    ///   later reads stay at 609:57. The reminder is skipped, the pass goes on
    ///   and installs a wake, and the 610 transition then happens.
    /// - `H`: the claim read and every later read are exactly H. The pass goes
    ///   on, the due reconcile at H records the owed end once, and is terminal.
    /// - `H+1ms`: the claim read and every later read are H + 1 ms. Nothing can
    ///   be written past H (option A), so the end stays owed. The claim's own
    ///   refusal is terminal at once, with no further owner read.
    /// - `control`: every read stays at 609:57 and the heads-up is delivered.
    @Test("Fresh global heads-up past its window or the horizon is refused without a packet",
          arguments: ["ask", "protected-ask", "auto", "protected-auto"])
    func globalHeadsUpOwnerReadingExpired(_ variant: String) throws {
        for sequence in ["control", "late10m", "edge", "1730", "H", "H+1ms"] {
            let x = try Rig(protected: variant.hasPrefix("protected"), bundle: "com.example.other",
                blocks: [.init(kind: .focus, start: 540, end: 609), .init(kind: .rest, start: 610, end: 630)]); defer { x.close() }
            let name = "\(variant) \(sequence)"
            try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
            try x.at(609, second: 57)
            let horizon = try x.audit().origin.coverage.endsAt, clock = x.f.clock, base = clock.now
            let start = try SelectedDayPlanTime.instant(on: x.f.first, minute: 610, in: x.f.zone)
            let dayOneLate = try SelectedDayPlanTime.instant(on: x.f.first, minute: 1050, in: x.f.zone)
            let target: Date? = switch sequence {
            case "late10m": base.addingTimeInterval(600)
            case "edge": start
            case "1730": dayOneLate
            case "H": horizon
            case "H+1ms": horizon.addingTimeInterval(0.001)
            default: nil
            }
            let sticky = sequence.hasPrefix("H")
            var claimReads = 0, readsAfter = 0, moved = false, atClaim: [String: String]?
            x.f.owner.holdClockForTesting {
                var at = base
                if let target, moved && sticky { readsAfter += 1; at = target }
                else if let target, Thread.callStackSymbols.contains(where: { $0.contains("claimHeadsUp") }) {
                    claimReads += 1
                    if !moved { moved = true; atClaim = try? x.f.bytes() }
                    at = target
                }
                return .init(wallTime: at, continuousTime: .init(scopeID: clock.scope, seconds: clock.seconds + at.timeIntervalSince(base)))
            }
            x.producer.reconcile()
            let s = try x.snapshot(), headsUps = try M3NativeAskEpisode.claims(s).filter { $0.channel == .headsUp }.count
            print("K9 \(name) post: state=\(x.producer.state) wake=\(x.producer.nextWake != nil) active=\(x.scheduler.activeCount) unack=\(x.f.owner.unacknowledgedCommand != nil) delivered=\(x.deliveries.claims.count) headsUpClaims=\(headsUps) claimReads=\(claimReads) readsAfter=\(readsAfter)")
            if target == nil {
                #expect(x.producer.state == .ready && x.deliveries.claims.count == 1 && headsUps == 1, "\(name): control did not deliver the heads-up")
                continue
            }
            #expect(moved, "\(name): the claimHeadsUp read was not reached")
            #expect(x.f.owner.unacknowledgedCommand == nil, "\(name): frozen command")
            #expect(x.deliveries.claims.isEmpty && headsUps == 0, "\(name): expired reminder delivered")
            #expect(throws: M3NativeSessionError.unsupportedMutation, "\(name): retry found a packet") { _ = try x.f.owner.retry() }
            if !sticky {
                #expect(x.producer.state == .ready && x.producer.nextWake != nil && x.scheduler.activeCount == 1, "\(name): producer \(x.producer.state), wake \(x.producer.nextWake != nil)")
                #expect(try x.f.bytes() == atClaim, "\(name): the refused claim wrote")
                x.f.attachClock(); try x.at(610)
                let before = try x.f.bytes()
                if let wake = x.producer.nextWake { x.producer.deadlineFired(wake) }
                let after = try x.snapshot()
                let transition: Bool
                if variant.hasSuffix("auto") {
                    let current = M3NativeAskEpisode.current(after)
                    transition = current?.kind == .rest && current?.startedAt == start
                } else {
                    transition = try M3NativeAskEpisode.pending(after)?.status == .awaitingDecision
                }
                print("K9 \(name) at610: state=\(x.producer.state) transition=\(transition) current=\(String(describing: M3NativeAskEpisode.current(after)?.kind))")
                let changed = try x.f.bytes() != before
                #expect(transition && changed, "\(name): the 610 transition did not happen")
                #expect(x.producer.state == .ready && x.f.owner.unacknowledgedCommand == nil, "\(name): after 610 \(x.producer.state)")
                continue
            }
            #expect(x.producer.state == .needsCoverage, "\(name): producer \(x.producer.state)")
            #expect(x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name): wake installed")
            if sequence == "H" { #expect(try x.f.bytes() != atClaim, "\(name): owed end not recorded at H") }
            else {
                #expect(try x.f.bytes() == atClaim, "\(name): wrote past the horizon")
                // The claim's own refusal is terminal: no further owner read.
                #expect(readsAfter == 0, "\(name): \(readsAfter) owner reads after the terminal claim refusal")
            }
            let terminal = try x.f.bytes()
            x.producer.retry(); x.producer.reconcile()
            #expect(x.f.owner.unacknowledgedCommand == nil && x.producer.state == .needsCoverage && x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name): not stable \(x.producer.state)")
            #expect(try x.f.bytes() == terminal, "\(name): repeat pass wrote")
            x.f.attachClock()
            try requireGlobalTerminal(x, "k9-headsup-" + name, owedEnd: sequence == "H+1ms")
        }
    }

    /// K9 (monotone in-day rows): the skips of `globalHeadsUpOwnerReadingExpired`
    /// on a clock that never goes back. After the claim read moves, every later
    /// owner read stays at the moved time. Measured at b3211cb, then pinned:
    /// - `late10m` (619:57) and `edge` (610:00): the skip leaves no packet and
    ///   delivers no heads-up. The same pass then reconciles the owed 610
    ///   transition. Ask opens its Pending; auto starts Rest at the moved
    ///   reading and delivers that start (not a heads-up) once. The producer
    ///   is `ready` with a wake. The next pass drains the queued recorder
    ///   result: auto writes exactly one delivery result for the `.started`
    ///   claim and nothing else, ask writes nothing. The pass after that is
    ///   byte-stable for every variant.
    /// - `1730` (day-1 17:30, after the 17:00 tracking end): the same pass
    ///   records the owed end and is terminal (`needsCoverage`).
    /// - `lease-in-window`: the lifecycle lease is revoked during an in-window
    ///   claim read. That genuine failure still blocks, with no packet and no
    ///   write.
    /// The past-H rows, valid or not, are in `globalHeadsUpClaimReadQualified`.
    @Test("Fresh global heads-up skip on a monotone clock, and lease loss at the claim read",
          arguments: ["ask", "protected-ask", "auto", "protected-auto"])
    func globalHeadsUpOwnerReadingExpiredMonotone(_ variant: String) throws {
        for sequence in ["late10m", "edge", "1730", "lease-in-window"] {
            let x = try Rig(protected: variant.hasPrefix("protected"), bundle: "com.example.other",
                blocks: [.init(kind: .focus, start: 540, end: 609), .init(kind: .rest, start: 610, end: 630)]); defer { x.close() }
            let name = "\(variant) \(sequence) monotone"
            try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
            try x.at(609, second: 57)
            let clock = x.f.clock, base = clock.now, life = x.life
            let start = try SelectedDayPlanTime.instant(on: x.f.first, minute: 610, in: x.f.zone)
            let dayOneLate = try SelectedDayPlanTime.instant(on: x.f.first, minute: 1050, in: x.f.zone)
            let target: Date = switch sequence {
            case "late10m": base.addingTimeInterval(600)
            case "edge": start
            case "1730": dayOneLate
            default: base.addingTimeInterval(0.5)
            }
            var readsAfter = 0, moved = false, atClaim: [String: String]?
            x.f.owner.holdClockForTesting {
                var at = base
                if moved { readsAfter += 1; at = target }
                else if Thread.callStackSymbols.contains(where: { $0.contains("claimHeadsUp") }) {
                    moved = true; atClaim = try? x.f.bytes(); at = target
                    if sequence.hasPrefix("lease") { life.revokeForTesting() }
                }
                return .init(wallTime: at, continuousTime: .init(scopeID: clock.scope, seconds: clock.seconds + at.timeIntervalSince(base)))
            }
            x.producer.reconcile()
            let s = try x.snapshot(), headsUps = try M3NativeAskEpisode.claims(s).filter { $0.channel == .headsUp }.count
            let current = M3NativeAskEpisode.current(s), pending = try M3NativeAskEpisode.pending(s)
            let changed = try x.f.bytes() != atClaim
            print("K9M \(name) post: state=\(x.producer.state) wake=\(x.producer.nextWake != nil) active=\(x.scheduler.activeCount) unack=\(x.f.owner.unacknowledgedCommand != nil) delivered=\(x.deliveries.claims.map { "\($0.channel)" }) headsUpClaims=\(headsUps) readsAfter=\(readsAfter) bytesChanged=\(changed) current=\(String(describing: current?.kind))@\(current.map { Int($0.startedAt.timeIntervalSince(start)) }.map(String.init) ?? "-") pending=\(String(describing: pending?.status))")
            #expect(moved && x.f.owner.unacknowledgedCommand == nil, "\(name): frozen command")
            #expect(headsUps == 0 && x.deliveries.claims.allSatisfy { $0.channel != .headsUp }, "\(name): expired heads-up delivered")
            #expect(throws: M3NativeSessionError.unsupportedMutation, "\(name): retry found a packet") { _ = try x.f.owner.retry() }
            switch sequence {
            case "late10m", "edge":
                #expect(x.producer.state == .ready && x.producer.nextWake != nil && x.scheduler.activeCount == 1, "\(name): producer \(x.producer.state)")
                #expect(changed, "\(name): the owed 610 transition was not reconciled in the same pass")
                if variant.hasSuffix("auto") {
                    #expect(current?.kind == .rest && current?.startedAt == target, "\(name): Rest not started at the moved reading")
                    #expect(x.deliveries.claims.map(\.channel) == [.started], "\(name): delivered \(x.deliveries.claims.map(\.channel))")
                } else {
                    #expect(pending?.status == .awaitingDecision && x.deliveries.claims.isEmpty, "\(name): Pending not opened")
                }
                // The pass after the skip drains the recorder result that the
                // `.started` dispatch queued (`processGlobal`, `recordDeliveryResult`).
                // Auto commits exactly that one delivery result: its event, the
                // command's journal commit, its two receipts and one session
                // revision, nothing else. Ask had no delivery and writes nothing.
                let pre = try x.snapshot(), preBytes = try x.f.bytes(), startedID = x.deliveries.claims.first?.claimID
                let preClaims = try M3NativeAskEpisode.claims(pre).count
                x.producer.reconcile()
                let post = try x.snapshot(), postBytes = try x.f.bytes()
                let newEvents = post.actionEvents.filter { e in !pre.actionEvents.contains { $0.eventID == e.eventID } }
                let newReceipts = post.actionReceipts.filter { r in !pre.actionReceipts.contains(r) }
                let kept = pre.actionEvents.allSatisfy { post.actionEvents.contains($0) } && pre.actionReceipts.allSatisfy { post.actionReceipts.contains($0) }
                let sameData = pre.plannedOccurrences == post.plannedOccurrences && pre.actualIntervals == post.actualIntervals
                    && pre.quarantine == post.quarantine && pre.planDocuments == post.planDocuments
                    && pre.reminderDocuments == post.reminderDocuments && pre.lifecycleIntervals == post.lifecycleIntervals
                    && pre.deviceIdentities == post.deviceIdentities && pre.retentionState == post.retentionState && pre.planProposals == post.planProposals
                let sameRuntimeIdentity = pre.runtime?.deviceID == post.runtime?.deviceID && pre.runtime?.configuration == post.runtime?.configuration
                    && pre.runtime?.onboarding == post.runtime?.onboarding && pre.runtime?.activeExecutionID == post.runtime?.activeExecutionID
                let revisionStep = (post.runtime?.sessionRevision ?? 0) - (pre.runtime?.sessionRevision ?? 0)
                let resultEvents = newEvents.filter { $0.kind == M3NativeDeliveryResult.eventKind }
                let result = resultEvents.first?.payload.flatMap { try? M3NativeWire.decode(M3NativeDeliveryResult.self, $0) }
                let postClaims = try M3NativeAskEpisode.claims(post).count
                let postPending = try M3NativeAskEpisode.pending(post)
                let sameEpisode = M3NativeAskEpisode.current(post) == current && postPending == pending
                print("K9M \(name) next-pass: newEvents=\(newEvents.map(\.kind).sorted()) result=\(result.map { "\($0.notification)/\($0.companion) started=\($0.claimID == startedID)" } ?? "-") receipts+\(newReceipts.count) revision+\(revisionStep) kept=\(kept) sameData=\(sameData) sameRuntimeIdentity=\(sameRuntimeIdentity) callbacks=\(x.deliveries.claims.count) claims=\(preClaims)->\(postClaims) sameEpisode=\(sameEpisode)")
                #expect(kept && sameData && sameRuntimeIdentity && postClaims == preClaims && sameEpisode
                    && x.deliveries.claims.count == (variant.hasSuffix("auto") ? 1 : 0), "\(name): the pass after the skip changed more than a delivery result")
                if variant.hasSuffix("auto") {
                    #expect(newEvents.map(\.kind).sorted() == [M3NativeDeliveryResult.eventKind, M3NativeWire.commitKind].sorted()
                        && resultEvents.count == 1 && startedID != nil && result?.claimID == startedID,
                        "\(name): the next pass wrote \(newEvents.map(\.kind)), not the one started result")
                    #expect(newReceipts.count == 2 && revisionStep == 1, "\(name): receipts +\(newReceipts.count), revision +\(revisionStep)")
                } else {
                    #expect(postBytes == preBytes && newEvents.isEmpty && newReceipts.isEmpty, "\(name): ask wrote on the pass after the skip")
                }
                let settled = postBytes
                x.producer.retry(); x.producer.reconcile()
                #expect(try x.f.bytes() == settled, "\(name): repeat pass wrote")
                #expect(x.producer.state == .ready && x.f.owner.unacknowledgedCommand == nil, "\(name): repeat \(x.producer.state)")
            case "1730":
                #expect(x.producer.state == .needsCoverage && x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name): producer \(x.producer.state)")
                #expect(changed && x.deliveries.claims.isEmpty, "\(name): owed end not recorded at 17:30")
                let terminal = try x.f.bytes()
                x.producer.retry(); x.producer.reconcile()
                #expect(try x.f.bytes() == terminal && x.producer.state == .needsCoverage && x.producer.nextWake == nil, "\(name): not stable")
                x.f.attachClock()
                try requireGlobalTerminal(x, "k9-headsup-" + name)
            default:
                #expect(x.producer.state == .blocked && x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name): producer \(x.producer.state)")
                #expect(!changed && x.deliveries.claims.isEmpty && readsAfter == 0, "\(name): wrote or read on after the lease loss")
            }
            x.f.attachClock()
        }
    }

    /// K9 (claim-read qualification): the claim's own owner reading decides
    /// the terminal refusal only after that same reading, and the leases it
    /// relies on, qualify. The producer observed the reminder as eligible at
    /// 609:57 (heads-up 609, Rest starts 610). Only the `claimHeadsUp` read
    /// is moved; on the two valid rows every later owner read stays there too.
    /// - `H`: valid, exactly H. The pass goes on and the due reconcile at H
    ///   records the owed day-1 end, once. Terminal (`needsCoverage`).
    /// - `H+1ms`: valid, H + 1 ms. Terminal at the claim: no further owner
    ///   read, no wake, no packet, no write (option A, the end stays owed).
    /// - In the same claim read at H + 1 ms, one input does not qualify:
    ///   - `revoked-past-H`: the lifecycle source is revoked;
    ///   - `fact-past-H`: a lifecycle fact arrives (interactivity becomes
    ///     unproved), so the lifecycle lease no longer admits;
    ///   - `scope-past-H`: a foreign continuous-clock scope;
    ///   - `continuous-past-H`: continuous time goes back;
    ///   - `front-past-H` (protected only): the frontmost source is revoked.
    ///   Each is `blocked`, with no packet, no write and no further owner read.
    /// - `scope-in-window`: a foreign scope on an in-window claim read
    ///   (609:57.5). The same qualification happens before any packet.
    ///
    /// Recovery, for every blocked row but the two revoked ones: the real clock
    /// returns at 609:58, inside the same Workday. For `fact-past-H` the
    /// queued fact, then a confirming one, are delivered through the
    /// producer's lifecycle path (`sourceDidChange`), which is what a real
    /// source change does. Then ordinary `reconcile()` on the same producer
    /// delivers the still-eligible heads-up once and installs a wake, and
    /// firing it at 610 makes the transition (Ask opens Pending, Auto starts
    /// Rest).
    /// A revoked source never admits again in this process. For those two
    /// rows the same in-day reconcile stays `blocked` and writes nothing,
    /// rather than ending coverage. (A same-category frontmost sample is
    /// coalesced and queues no fact, so it cannot stand in for a transient
    /// frontmost loss here.)
    @Test("Fresh global heads-up decides past H only on a qualified claim read; invalid reads block and recover",
          arguments: ["ask", "protected-ask", "auto", "protected-auto"])
    func globalHeadsUpClaimReadQualified(_ variant: String) throws {
        var sequences = ["H", "H+1ms", "revoked-past-H", "fact-past-H", "scope-past-H", "continuous-past-H", "scope-in-window"]
        if variant.hasPrefix("protected") { sequences.append("front-past-H") }
        for sequence in sequences {
            let x = try Rig(protected: variant.hasPrefix("protected"), bundle: "com.example.other",
                blocks: [.init(kind: .focus, start: 540, end: 609), .init(kind: .rest, start: 610, end: 630)]); defer { x.close() }
            let name = "\(variant) \(sequence) claim-read"
            try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
            try x.at(609, second: 57)
            let horizon = try x.audit().origin.coverage.endsAt, clock = x.f.clock, base = clock.now, baseReading = clock.read()
            let life = x.life, front = x.front
            let start = try SelectedDayPlanTime.instant(on: x.f.first, minute: 610, in: x.f.zone)
            let target: Date = switch sequence {
            case "H": horizon
            case "scope-in-window": base.addingTimeInterval(0.5)
            default: horizon.addingTimeInterval(0.001)
            }
            let valid = sequence == "H" || sequence == "H+1ms"
            let lifeFacts = life.queuedFactsForTesting.count
            var readsAfter = 0, moved = false, atClaim: [String: String]?
            x.f.owner.holdClockForTesting {
                var at = base, scope = clock.scope, seconds: Double? = nil
                if moved { readsAfter += 1; if valid { at = target } }
                else if Thread.callStackSymbols.contains(where: { $0.contains("claimHeadsUp") }) {
                    moved = true; atClaim = try? x.f.bytes(); at = target
                    switch sequence {
                    case "revoked-past-H": life.revokeForTesting()
                    case "fact-past-H": life.emitForTesting(interactivity: .unproved, reading: baseReading)
                    case "front-past-H": front?.revokeForTesting()
                    case "scope-past-H", "scope-in-window": scope = UUID()
                    case "continuous-past-H": seconds = 0
                    default: break
                    }
                }
                return .init(wallTime: at, continuousTime: .init(scopeID: scope, seconds: seconds ?? clock.seconds + at.timeIntervalSince(base)))
            }
            x.producer.reconcile()
            let s = try x.snapshot(), headsUps = try M3NativeAskEpisode.claims(s).filter { $0.channel == .headsUp }.count
            let changed = try x.f.bytes() != atClaim
            print("K9Q \(name) post: state=\(x.producer.state) wake=\(x.producer.nextWake != nil) active=\(x.scheduler.activeCount) unack=\(x.f.owner.unacknowledgedCommand != nil) delivered=\(x.deliveries.claims.map { "\($0.channel)" }) headsUpClaims=\(headsUps) readsAfter=\(readsAfter) bytesChanged=\(changed) lifeFacts=\(life.queuedFactsForTesting.count) frontFacts=\(front?.queuedFactsForTesting.count ?? 0)")
            #expect(moved, "\(name): the claimHeadsUp read was not reached")
            #expect(x.f.owner.unacknowledgedCommand == nil, "\(name): frozen command")
            #expect(headsUps == 0 && x.deliveries.claims.isEmpty, "\(name): delivered \(x.deliveries.claims.map(\.channel))")
            #expect(throws: M3NativeSessionError.unsupportedMutation, "\(name): retry found a packet") { _ = try x.f.owner.retry() }
            #expect(x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name): wake installed")
            if valid {
                #expect(x.producer.state == .needsCoverage, "\(name): producer \(x.producer.state)")
                if sequence == "H" { #expect(changed, "\(name): owed end not recorded at H") }
                else { #expect(!changed && readsAfter == 0, "\(name): wrote (\(changed)) or read on (\(readsAfter)) past the horizon") }
                let terminal = try x.f.bytes()
                x.producer.retry(); x.producer.reconcile()
                #expect(x.f.owner.unacknowledgedCommand == nil && x.producer.state == .needsCoverage && x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name): not stable \(x.producer.state)")
                #expect(try x.f.bytes() == terminal, "\(name): repeat pass wrote (the owed end is recorded at most once)")
                x.f.attachClock()
                try requireGlobalTerminal(x, "k9-claim-read-" + name, owedEnd: sequence == "H+1ms")
                continue
            }
            #expect(x.producer.state == .blocked, "\(name): an unqualified claim read did not block, got \(x.producer.state)")
            #expect(!changed && readsAfter == 0, "\(name): wrote (\(changed)) or read on (\(readsAfter)) after the refusal")
            if sequence == "fact-past-H" { #expect(life.queuedFactsForTesting.count == lifeFacts + 1, "\(name): the lifecycle fact was not kept") }
            // Recovery: the real clock, inside the same Workday.
            x.f.attachClock(); try x.at(609, second: 58)
            if sequence == "revoked-past-H" || sequence == "front-past-H" {
                let blocked = try x.f.bytes()
                x.producer.reconcile()
                #expect(x.producer.state == .blocked && x.producer.nextWake == nil && x.f.owner.unacknowledgedCommand == nil, "\(name): revoked source, in-day reconcile gave \(x.producer.state)")
                #expect(try x.f.bytes() == blocked && x.deliveries.claims.isEmpty, "\(name): revoked source wrote on the in-day reconcile")
                continue
            }
            if sequence == "fact-past-H" {
                x.producer.sourceDidChange()
                print("K9Q \(name) unproved delivered: state=\(x.producer.state) unack=\(x.f.owner.unacknowledgedCommand != nil) mode=\(String(describing: try x.audit().latest.lifecycleState?.mode)) lifeFacts=\(life.queuedFactsForTesting.count)")
                #expect(x.f.owner.unacknowledgedCommand == nil && life.queuedFactsForTesting.isEmpty, "\(name): the kept fact was not delivered")
                life.emitForTesting(interactivity: .confirmed, reading: x.f.clock.read()); x.producer.sourceDidChange()
                print("K9Q \(name) confirmed delivered: state=\(x.producer.state) unack=\(x.f.owner.unacknowledgedCommand != nil) mode=\(String(describing: try x.audit().latest.lifecycleState?.mode)) lifeFacts=\(life.queuedFactsForTesting.count)")
            }
            x.producer.reconcile()
            let r = try x.snapshot(), recovered = try M3NativeAskEpisode.claims(r).filter { $0.channel == .headsUp }.count
            print("K9Q \(name) recovered: state=\(x.producer.state) wake=\(x.producer.nextWake.map { "\($0.kind)@\(Int($0.at.timeIntervalSince(start)))" } ?? "-") active=\(x.scheduler.activeCount) unack=\(x.f.owner.unacknowledgedCommand != nil) delivered=\(x.deliveries.claims.map { "\($0.channel)" }) headsUpClaims=\(recovered) lifeFacts=\(life.queuedFactsForTesting.count) frontFacts=\(front?.queuedFactsForTesting.count ?? 0)")
            #expect(x.producer.state == .ready && x.producer.nextWake != nil && x.scheduler.activeCount == 1 && x.f.owner.unacknowledgedCommand == nil, "\(name): recovery gave \(x.producer.state), wake \(x.producer.nextWake != nil)")
            #expect(recovered == 1 && x.deliveries.claims.map(\.channel) == [.headsUp], "\(name): recovery delivered \(x.deliveries.claims.map(\.channel))")
            try x.at(610)
            let before = try x.f.bytes()
            if let wake = x.producer.nextWake { x.producer.deadlineFired(wake) }
            let after = try x.snapshot()
            let transition: Bool
            if variant.hasSuffix("auto") {
                let current = M3NativeAskEpisode.current(after)
                transition = current?.kind == .rest && current?.startedAt == start
            } else {
                transition = try M3NativeAskEpisode.pending(after)?.status == .awaitingDecision
            }
            print("K9Q \(name) at610: state=\(x.producer.state) transition=\(transition) current=\(String(describing: M3NativeAskEpisode.current(after)?.kind)) delivered=\(x.deliveries.claims.map { "\($0.channel)" })")
            let advanced = try x.f.bytes() != before
            #expect(transition && advanced, "\(name): the 610 transition did not happen after recovery")
            #expect(x.producer.state == .ready && x.f.owner.unacknowledgedCommand == nil, "\(name): after 610 \(x.producer.state)")
        }
    }

    /// R2-F2-C: an interactive protected global lineage whose frontmost
    /// source is unavailable (protection waiting) at the tracking end is
    /// terminal at the 17:00 reconcile, not .noninteractive.
    @Test("Protected source waiting at tracking end is terminal", arguments: ["protected-ask", "protected-auto"])
    func globalProtectedWaitingAtTrackingEnd(_ variant: String) throws {
        let x = try Rig(protected: true, bundle: "com.example.other"); defer { x.close() }
        try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
        for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
        try x.at(990); x.front?.emitForTesting(bundleIdentifier: nil, reading: x.f.clock.read()); x.producer.reconcile()
        #expect(try x.audit().context.protection?.waiting == true, "\(variant): fixture must leave the protected source waiting")
        #expect(try x.audit().latest.lifecycleState?.mode == .interactive, "\(variant): fixture must stay interactive")
        try x.at(1020); x.producer.reconcile()
        #expect(try x.audit().context.protection?.waiting == true, "\(variant): source no longer waiting at 17:00")
        #expect(x.producer.state == .needsCoverage, "\(variant): 17:00 state \(x.producer.state)")
        #expect(x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(variant): 17:00 wake installed")
        #expect(x.f.owner.unacknowledgedCommand == nil, "\(variant): 17:00 frozen command")
        try at2(x, 615); x.producer.reconcile()
        try requireGlobalTerminal(x, "waiting-" + variant)
        try x.readers("waiting-day2-" + variant)
    }

    /// R2-F2-F1: the end is fixed by the first adoption alone. A later policy
    /// save before it never moves it (no coverage extension); a
    /// legacy lineage adopting in the gap after day 1 tracks day 2 as its first
    /// tracked Workday (N7(b), recorded explicitly).
    @Test("Tracking end is fixed at first adoption", arguments: ["second-save", "gap-adoption"])
    func globalTrackingEndFixedAtAdoption(_ variant: String) throws {
        let x = try Rig(bundle: "com.example.other"); defer { x.close() }
        let dayEnd = try SelectedDayPlanTime.instant(on: x.f.first, minute: 1020, in: x.f.zone)
        let day2End = try SelectedDayPlanTime.instant(on: x.f.second, minute: 1020, in: x.f.zone)
        #expect(try x.audit().context.globalTrackingEnd == nil)
        if variant == "second-save" {
            try x.policy(.askFirst)
            #expect(try x.audit().context.globalTrackingEnd == dayEnd)
            for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
            try x.at(720); try x.policy(.automatic)
            try x.at(960); try x.policy(.askFirst)
            #expect(try x.audit().context.globalTrackingEnd == dayEnd, "a second save moved the end")
            for minute in [1020, 1200] { try x.at(minute); x.producer.reconcile() }
            for minute in [545, 615] { try at2(x, minute); x.producer.reconcile() }
            try requireGlobalTerminal(x, "second-save")
        } else {
            for minute in [610, 640, 660, 1020] { try x.at(minute); x.producer.reconcile() }
            try x.at(1200); try x.policy(.automatic)
            #expect(try x.audit().context.globalTrackingEnd == day2End, "gap adoption must track day 2")
        }
        try x.readers("fixed-end-" + variant)
    }

    /// R2-F2-G1: the derive/replay layer itself refuses an execution-policy
    /// save at or after the tracking end, so a foreign or corrupt journal
    /// carrying one fails replay (replay runs this same derive per commit).
    /// The owner cannot write such a save, so it is forged below the owner
    /// from the lineage's own committed save command; a save forged the same
    /// way at 16:59:59 is the control that derives.
    @Test("Derive refuses a policy save at or after tracking end", arguments: ["ask", "auto"])
    func globalPolicySaveAfterTrackingEndRefusedByDerive(_ variant: String) throws {
        let x = try Rig(bundle: "com.example.other"); defer { x.close() }
        let first: SelectedDayPlanStartPolicy = variant == "ask" ? .askFirst : .automatic
        let second: SelectedDayPlanStartPolicy = variant == "ask" ? .automatic : .askFirst
        let dayEnd = try SelectedDayPlanTime.instant(on: x.f.first, minute: 1020, in: x.f.zone)
        try x.policy(first)
        let template = try x.audit().latest.command
        #expect(template.isExecutionPolicy)
        for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
        // Control (b): 16:59:59 is before the end. The forged save derives, and
        // the real owner save there is accepted without moving the end.
        try x.at(1019, second: 59)
        #expect(try forgedPolicySave(x, template: template, second).receipt.effects.executionPolicy?.child.state.mode == second)
        try x.policy(second)
        let saved = try x.audit().context
        #expect(saved.globalPolicy?.mode == second && saved.globalTrackingEnd == dayEnd, "16:59:59 save moved the end")
        // Exactly at endsAt with the day-1 Actual still open: the existing
        // Workday-ended clause already refuses.
        try x.at(1020)
        #expect(M3NativeAskEpisode.current(try x.snapshot()) != nil)
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try forgedPolicySave(x, template: template, first) }
        // Exactly at endsAt after the ordinary reconcile closed it, and on day 2
        // at 09:05: only the tracking end refuses (G1).
        x.producer.reconcile()
        for (label, move) in [("17:00", { () throws in }), ("day-2 09:05", { try at2(x, 545) })] {
            try move()
            let bytes = try x.f.bytes(), audit = try x.audit(), snapshot = try x.snapshot()
            #expect(audit.context.globalTrackingEnded(snapshot, at: x.f.clock.now), "\(label): fixture must be past tracking end")
            #expect(throws: M3NativeSessionError.invalidAuthority, "\(label): derive accepted a save after tracking end") { _ = try forgedPolicySave(x, template: template, first) }
            #expect(try x.f.bytes() == bytes && x.audit().context.globalTrackingEnd == dayEnd)
        }
        x.producer.reconcile(); try at2(x, 615); x.producer.reconcile()
        try requireGlobalTerminal(x, "derive-refusal-" + variant)
        try x.readers("derive-refusal-" + variant)
    }

    /// R2-F2-G1/H1: forges an execution-policy save below the owner from the
    /// lineage's own committed save command (same root, device, domain, scope
    /// and process), re-keyed to the current state and clock, and derives it
    /// exactly as replay does for each commit.
    func forgedPolicySave(_ x: Rig, template: M3NativeSessionCommand, _ mode: SelectedDayPlanStartPolicy) throws -> M3NativeReceiptAuthority.Derivation {
        let before = try x.snapshot(), audit = try x.audit(), version = try x.f.owner.executionPolicyVersion()
        let change = M3NativeExecutionPolicyChange(mode: mode, expectedConfigurationRevision: version.configurationRevision,
            expectedConfigurationDigest: version.configurationDigest, expectedPolicyGeneration: version.policyGeneration,
            expectedSettingsGeneration: version.settingsGeneration)
        func json<T: Encodable>(_ value: T) throws -> Any { try JSONSerialization.jsonObject(with: M3NativeWire.encode(value), options: .fragmentsAllowed) }
        var fields = try #require(try json(template) as? [String: Any])
        fields["operationID"] = try json(UUID())
        fields["operation"] = try json(M3NativeSessionOperation.executionPolicy(change))
        fields["reading"] = try json(x.f.clock.read())
        fields["expectedRevision"] = try #require(before.runtime?.sessionRevision)
        fields["expectedStateDigest"] = try M3NativeReceiptAuthority.stateDigest(before)
        fields["previousCommitDigest"] = audit.latestDigest
        fields["lifecycleRequest"] = try json(x.life.freeze(includeFacts: false))
        fields["expectedPolicyGeneration"] = try audit.context.policyGeneration.map(json)
        fields["expectedSettingsGeneration"] = try audit.context.settingsGeneration.map(json)
        let command = try M3NativeWire.decode(M3NativeSessionCommand.self, JSONSerialization.data(withJSONObject: fields))
        return try M3NativeReceiptAuthority.derive(command, origin: audit.origin, before: before, prior: audit.latest, context: audit.context)
    }

    /// R2-F2-H1: the guard checks the command reading, not the prior
    /// checkpoint. No Actual is open after an unproved lock at 15:00, and no
    /// command runs at 17:00, so the latest checkpoint stays at 15:30, before
    /// the end. A forged save at exactly 17:00 and on day 2 at 09:05 must
    /// still be refused; a forged save at 16:59:59 in the same shape derives.
    @Test("Derive refuses a policy save after tracking end with no command at the end", arguments: ["ask", "auto"])
    func globalPolicySaveAfterTrackingEndNoCommandRefusedByDerive(_ variant: String) throws {
        let x = try Rig(bundle: "com.example.other"); defer { x.close() }
        let first: SelectedDayPlanStartPolicy = variant == "ask" ? .askFirst : .automatic
        let second: SelectedDayPlanStartPolicy = variant == "ask" ? .automatic : .askFirst
        let dayEnd = try SelectedDayPlanTime.instant(on: x.f.first, minute: 1020, in: x.f.zone)
        try x.policy(first)
        let template = try x.audit().latest.command
        #expect(template.isExecutionPolicy)
        for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
        try x.at(900); x.life.emitForTesting(added: [.locked], interactivity: .unproved, reading: x.f.clock.read()); _ = try x.f.owner.receiveLifecycle()
        try x.at(930); x.life.emitForTesting(removed: [.locked], interactivity: .unproved, reading: x.f.clock.read()); _ = try x.f.owner.receiveLifecycle()
        let checkpoint = try x.audit().latest.checkpoint.at
        #expect(M3NativeAskEpisode.current(try x.snapshot()) == nil, "fixture must have no open Actual")
        #expect(checkpoint < dayEnd, "fixture checkpoint must precede the tracking end")
        // Control: same shape before the end derives.
        try x.at(1019, second: 59)
        #expect(try forgedPolicySave(x, template: template, second).receipt.effects.executionPolicy?.child.state.mode == second)
        for (label, move) in [("17:00", { try x.at(1020) }), ("day-2 09:05", { try at2(x, 545) })] {
            try move()
            let bytes = try x.f.bytes(), audit = try x.audit(), snapshot = try x.snapshot()
            // The scenario cannot silently degrade: no command ran, so the
            // checkpoint is still before the end while the reading is past it.
            #expect(audit.latest.checkpoint.at == checkpoint && checkpoint < dayEnd, "\(label): a command moved the checkpoint")
            #expect(!audit.context.globalTrackingEnded(snapshot, at: audit.latest.checkpoint.at), "\(label): checkpoint already past end")
            #expect(audit.context.globalTrackingEnded(snapshot, at: x.f.clock.now), "\(label): fixture must be past tracking end")
            #expect(throws: M3NativeSessionError.invalidAuthority, "\(label): derive accepted a save after tracking end") { _ = try forgedPolicySave(x, template: template, second) }
            #expect(try x.f.bytes() == bytes && x.audit().context.globalTrackingEnd == dayEnd)
        }
    }

    /// R2-F2-N3: a changed Protected Apps list after the saved global tracking
    /// end gets the ordinary terminal refusal before a handover is staged or a
    /// settings command frozen, in the gap and inside day 2. Controls: a
    /// changed save before the end, an unchanged save after it, and a save at
    /// exactly 17:00 that still performs the owed day-1 closure.
    @Test("Protected Apps save after global tracking end refuses before staging", arguments: ["protected-ask", "protected-auto"])
    func globalProtectedSaveAfterTrackingEnd(_ variant: String) throws {
        let early = ProtectedApplicationSelection(bundleIdentifier: "com.example.early", displayName: "Early")
        let late = ProtectedApplicationSelection(bundleIdentifier: "com.example.late", displayName: "Late")
        for path in ["reconciled", "owed-at-end"] {
            let x = try Rig(protected: true, bundle: "com.example.other"); defer { x.close() }
            let name = variant + "-" + path
            let dayEnd = try SelectedDayPlanTime.instant(on: x.f.first, minute: 1020, in: x.f.zone)
            try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
            for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
            // Control: a changed list before the end is saved and acknowledged.
            try x.at(1000)
            try x.list(.add(early))
            #expect(x.f.owner.unacknowledgedCommand == nil && x.producer.state != .blocked, "\(name): pre-end save")
            try x.at(1020)
            if path == "reconciled" {
                x.producer.reconcile()
                #expect(x.producer.state == .needsCoverage, "\(name): day-1 end \(x.producer.state)")
            } else {
                // Exactly at the end with day 1 still open: the save refuses
                // after the owed closure, without staging the new list.
                #expect(M3NativeAskEpisode.current(try x.snapshot()) != nil, "\(name): fixture must have an open day-1 Actual")
                let configuration = try x.snapshot().runtime?.configuration
                #expect(throws: M3NativeSessionError.missingCoverage) { try x.list(.add(late)) }
                #expect(try x.snapshot().actualIntervals.allSatisfy { $0.endedAt.map { $0 <= dayEnd } ?? false }, "\(name): owed closure not recorded")
                #expect(try x.snapshot().runtime?.configuration == configuration, "\(name): list changed at end")
            }
            for (label, move) in [("gap 20:00", { try x.at(1200) }), ("day-2 09:30", { try at2(x, 570) })] {
                try move()
                let bytes = try x.f.bytes(), context = try x.audit().context, snapshot = try x.snapshot()
                let facts = try #require(x.front).queuedFactsForTesting
                // Control: an unchanged save stays unchanged and terminal.
                let version = try x.producer.protectedSettingsVersion()
                guard case .unchanged = try x.producer.changeProtectedSettings(.init(mutation: .remove("com.example.absent"),
                    expectedConfigurationRevision: version.configurationRevision, expectedConfigurationDigest: version.configurationDigest,
                    expectedSettingsGeneration: version.settingsGeneration)) else { Issue.record("\(name) \(label): unchanged save changed"); continue }
                #expect(x.producer.state == .needsCoverage, "\(name) \(label): unchanged save state \(x.producer.state)")
                // The changed save is the normal terminal refusal.
                #expect(throws: M3NativeSessionError.missingCoverage, "\(name) \(label): changed save not refused") { try x.list(.add(late)) }
                #expect(x.f.owner.unacknowledgedCommand == nil, "\(name) \(label): frozen settings command")
                #expect(x.producer.state == .needsCoverage && x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name) \(label): producer \(x.producer.state)")
                #expect(try x.f.bytes() == bytes && x.snapshot() == snapshot, "\(name) \(label): durable state changed")
                let after = try x.audit().context
                #expect(after.settingsGeneration == context.settingsGeneration && after.effectiveProtection == context.effectiveProtection, "\(name) \(label): settings generation changed")
                // No handover staged: the source still freezes and keeps its queue.
                #expect(try #require(x.front).queuedFactsForTesting == facts && x.front?.oldFrozenFactsForTesting == facts, "\(name) \(label): source staged a handover")
                x.producer.reconcile()
                #expect(x.producer.state == .needsCoverage, "\(name) \(label): not stable \(x.producer.state)")
            }
            try at2(x, 615); x.producer.reconcile()
            try requireGlobalTerminal(x, "protected-save-" + name)
            try x.readers("protected-save-day2-" + name)
        }
    }

    /// R2-F2-N3: replay itself refuses a protected-settings save after the
    /// tracking end. Forged below the owner from the lineage's own committed
    /// command, with a handover built exactly as the source stages one.
    @Test("Derive refuses a Protected Apps save after tracking end", arguments: ["protected-ask", "protected-auto"])
    func globalProtectedSaveAfterTrackingEndRefusedByDerive(_ variant: String) throws {
        let x = try Rig(protected: true, bundle: "com.example.other"); defer { x.close() }
        let late = ProtectedApplicationSelection(bundleIdentifier: "com.example.late", displayName: "Late")
        try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
        let template = try x.audit().latest.command
        for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
        try x.at(1019, second: 59)
        #expect(try forgedProtectedSave(x, template: template, .add(late)).receipt.effects.protectedSettings != nil, "16:59:59 forged save must derive")
        // R2-F2-N3b: exactly at 17:00 with the day-1 Actual still open, the
        // open Actual's Workday has ended; replay refuses as the policy derive does.
        try x.at(1020)
        #expect(M3NativeAskEpisode.current(try x.snapshot()) != nil, "fixture must have an open day-1 Actual at 17:00")
        #expect(throws: M3NativeSessionError.invalidAuthority, "17:00 open Actual: derive accepted a list save after its Workday end") { _ = try forgedProtectedSave(x, template: template, .add(late)) }
        x.producer.reconcile()
        for (label, move) in [("17:00", { () throws in }), ("day-2 09:05", { try at2(x, 545) })] {
            try move()
            let bytes = try x.f.bytes()
            #expect(try x.audit().context.globalTrackingEnded(x.snapshot(), at: x.f.clock.now), "\(label): fixture must be past tracking end")
            #expect(throws: M3NativeSessionError.invalidAuthority, "\(label): derive accepted a list save after tracking end") { _ = try forgedProtectedSave(x, template: template, .add(late)) }
            #expect(try x.f.bytes() == bytes)
        }
        x.producer.reconcile(); try at2(x, 615); x.producer.reconcile()
        try requireGlobalTerminal(x, "protected-derive-refusal-" + variant)
    }

    func forgedProtectedSave(_ x: Rig, template: M3NativeSessionCommand, _ mutation: M3NativeProtectedSettingsMutation) throws -> M3NativeReceiptAuthority.Derivation {
        let before = try x.snapshot(), audit = try x.audit(), version = try x.f.owner.protectedSettingsVersion()
        let bytes = try #require(before.runtime?.configuration), lifecycle = try #require(audit.latest.lifecycleState)
        let change = M3NativeProtectedSettingsChange(mutation: mutation, expectedConfigurationRevision: version.configurationRevision,
            expectedConfigurationDigest: version.configurationDigest, expectedSettingsGeneration: version.settingsGeneration)
        #expect(audit.context.hasAuthoredConfiguration)
        let operationID = UUID(), reading = x.f.clock.read()
        let after = try #require(try M3NativeProtectedSettings.successor(change, configuration: bytes, generation: audit.context.settingsGeneration))
        let next = try M3NativeEffectiveProtectedAuthority(origin: audit.origin, configuration: after,
            mode: M3NativeProtectedSettings.mode(audit.origin, prior: audit.latest), generation: operationID)
        func json<T: Encodable>(_ value: T) throws -> Any { try JSONSerialization.jsonObject(with: M3NativeWire.encode(value), options: .fragmentsAllowed) }
        // The handover exactly as M3NativeFrontmostSource.stageSettings builds it.
        let datum = ProtectedApplicationSelection.canonicalIdentity("com.example.other")
        let registration = M3NativeProtectedSettingsHandover.registration(operationID: operationID,
            root: template.root, scope: template.executorScope, process: template.process, session: lifecycle.sessionID,
            clockScope: reading.continuousTime.scopeID, digest: next.selectedDigest)
        let baseline: [String: Any] = try ["eventID": json(M3NativeWire.id(operationID, "protected-settings-baseline")),
            "firstSequence": 1, "sequence": 1, "firstObserved": json(reading), "observed": json(reading),
            "firstBundleID": datum, "bundleID": datum, "baseline": true]
        let handover = try M3NativeWire.decode(M3NativeProtectedSettingsHandover.self,
            JSONSerialization.data(withJSONObject: ["registration": json(registration), "baseline": baseline]))
        var fields = try #require(try json(template) as? [String: Any])
        fields["operationID"] = try json(operationID)
        fields["operation"] = try json(M3NativeSessionOperation.protectedSettings(change))
        fields["reading"] = try json(reading)
        fields["expectedRevision"] = try #require(before.runtime?.sessionRevision)
        fields["expectedStateDigest"] = try M3NativeReceiptAuthority.stateDigest(before)
        fields["previousCommitDigest"] = audit.latestDigest
        fields["lifecycleRequest"] = try json(x.life.freeze(includeFacts: false))
        fields["frontmostRequest"] = try json(#require(x.front).freeze(includeFacts: false))
        fields["settingsHandover"] = try json(handover)
        fields["expectedPolicyGeneration"] = try audit.context.policyGeneration.map(json)
        fields["expectedSettingsGeneration"] = try audit.context.settingsGeneration.map(json)
        let command = try M3NativeWire.decode(M3NativeSessionCommand.self, JSONSerialization.data(withJSONObject: fields))
        return try M3NativeReceiptAuthority.derive(command, origin: audit.origin, before: before, prior: audit.latest, context: audit.context)
    }

    /// R2-F2-N2: a manual Focus/Rest after the completed global tracking end
    /// is refused before any command is constructed or frozen (the reviewer's
    /// D2/D6 shape): unchanged durable state, no outstanding packet, and the
    /// same stable terminal state, in the gap and inside day 2.
    @Test("Manual Focus/Rest after global tracking end refuses before freezing",
          arguments: ["ask", "auto", "protected-ask", "protected-auto"])
    func globalManualAfterTrackingEnd(_ variant: String) throws {
        for path in ["gap-focus", "gap-rest", "day2-focus", "day2-rest"] {
            let x = try Rig(protected: variant.hasPrefix("protected"), bundle: "com.example.other"); defer { x.close() }
            let name = variant + "-" + path
            try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
            for minute in [610, 640, 660, 1020] { try x.at(minute); x.producer.reconcile() }
            #expect(x.producer.state == .needsCoverage, "\(name): day-1 end \(x.producer.state)")
            if path.hasPrefix("gap") { try x.at(1200) } else { try at2(x, 570) }
            let bytes = try x.f.bytes(), snapshot = try x.snapshot(), version = try x.producer.executionPolicyVersion()
            #expect(throws: M3NativeSessionError.missingCoverage, "\(name): manual not refused as terminal") {
                try x.producer.manual(path.hasSuffix("focus") ? .manualFocus : .manualRest,
                    expectedSettingsGeneration: version.settingsGeneration, expectedPolicyGeneration: version.policyGeneration)
            }
            #expect(x.f.owner.unacknowledgedCommand == nil, "\(name): frozen manual command")
            #expect(x.producer.state == .needsCoverage && x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name): producer \(x.producer.state)")
            #expect(try x.f.bytes() == bytes && x.snapshot() == snapshot, "\(name): durable state changed")
            // Stable: nothing is left to retry, and later reconciles stay terminal.
            #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try x.f.owner.retry() }
            x.producer.reconcile()
            #expect(x.producer.state == .needsCoverage, "\(name): not stable \(x.producer.state)")
            try at2(x, 615); x.producer.reconcile()
            try requireGlobalTerminal(x, "manual-" + name)
            try x.readers("manual-day2-" + name)
        }
    }

    /// R2-F2-N2 control: the preflight refuses only fresh commands. A manual
    /// packet frozen by a genuine failed write, or committed with its ACK lost,
    /// before the end keeps its exact immutable retry.
    @Test("Frozen manual packet before tracking end keeps its exact retry", arguments: ["failed-write", "lost-ACK"])
    func globalManualFrozenRetry(_ kind: String) throws {
        let x = try Rig(bundle: "com.example.other"); defer { x.close() }
        try x.policy(.automatic)
        for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
        try x.at(1000)
        let version = try x.producer.executionPolicyVersion()
        x.f.repository.failNativeSessionForTesting(kind == "lost-ACK" ? .afterCommit : .beforeMutation)
        #expect(throws: M3NativeSessionError.injectedFailure) {
            try x.producer.manual(.manualFocus, expectedSettingsGeneration: version.settingsGeneration, expectedPolicyGeneration: version.policyGeneration)
        }
        let command = try #require(x.f.owner.unacknowledgedCommand)
        let committed = try x.snapshot()
        let ack = try x.f.owner.retry()
        #expect(x.f.owner.unacknowledgedCommand == nil && ack.receipt != nil, "\(kind): exact retry did not ACK")
        #expect(try x.audit().latest.command == command, "\(kind): retry changed the frozen packet")
        if kind == "lost-ACK" { #expect(try x.snapshot() == committed, "\(kind): lost-ACK retry wrote again") }
        #expect(try x.snapshot().actualIntervals.contains { $0.kind == .focus && $0.endedAt == nil }, "\(kind): manual Focus not open")
    }

    /// R2-F2-C5 (lost-ACK after the end): a manual packet committed at 16:40
    /// whose ACK was lost is retried only after the tracking end. The retry is
    /// the exact durable receipt replay (no new write, same packet, no proof);
    /// a reconcile then records only the owed 17:00 end and settles terminal,
    /// the same history whether the owner or the producer retries. The
    /// failed-write (uncommitted) packet past the end stays open (I2).
    @Test("Lost-ACK manual packet retried after tracking end ACKs exactly", arguments: ["17:30", "day-2 09:30"])
    func globalManualLostACKRetryAfterEnd(_ when: String) throws {
        var delivered: [String: String] = [:]
        for path in ["owner", "producer"] {
            let x = try Rig(bundle: "com.example.other"); defer { x.close() }
            let name = "\(when) \(path)"
            try x.policy(.automatic)
            for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
            try x.at(1000)
            let version = try x.producer.executionPolicyVersion()
            x.f.repository.failNativeSessionForTesting(.afterCommit)
            #expect(throws: M3NativeSessionError.injectedFailure) {
                try x.producer.manual(.manualFocus, expectedSettingsGeneration: version.settingsGeneration, expectedPolicyGeneration: version.policyGeneration)
            }
            let command = try #require(x.f.owner.unacknowledgedCommand)
            let committed = try x.f.bytes()
            #expect(try x.audit().latest.command == command, "\(name): fixture packet not committed")
            if when == "17:30" { try x.at(1050) } else { try at2(x, 570) }
            // Past the day-1 tracking end (17:00), with the committed manual
            // Focus still open: globalTrackingEnded turns true only once the
            // owed 17:00 reconcile closes it, after the retry.
            let dayEnd = try SelectedDayPlanTime.instant(on: x.f.first, minute: 1020, in: x.f.zone)
            #expect(try x.f.clock.now > dayEnd && M3NativeAskEpisode.current(x.snapshot()) != nil, "\(name): fixture must be past tracking end with the Focus open")
            if path == "owner" {
                // R2-F2-C6 (K4): a refused owner retry records an issue and
                // moves on, so the producer path is still checked on its own.
                let ack: M3NativeSessionOwner.Publication
                do { ack = try x.f.owner.retry() } catch { Issue.record("\(name): owner retry threw \(error)"); continue }
                guard let receipt = ack.receipt else { Issue.record("\(name): retry returned no receipt"); continue }
                #expect(receipt.operationID == command.operationID && receipt.commitID == command.frameID, "\(name): not the exact receipt")
                #expect(ack.proof == nil, "\(name): retry after the end published an execution proof")
                #expect(x.f.owner.unacknowledgedCommand == nil, "\(name): retry after the end did not ACK")
                #expect(try x.f.bytes() == committed, "\(name): lost-ACK retry wrote again")
                #expect(try x.audit().latest.command == command, "\(name): retry changed the frozen packet")
                x.producer.reconcile()
            } else {
                x.producer.retry()
                #expect(x.f.owner.unacknowledgedCommand == nil, "\(name): retry after the end did not ACK")
            }
            #expect(throws: M3NativeSessionError.unsupportedMutation, "\(name): a packet remains") { _ = try x.f.owner.retry() }
            let settled = try x.f.bytes()
            x.producer.reconcile()
            #expect(try x.f.bytes() == settled, "\(name): terminal reconcile wrote")
            try requireGlobalTerminal(x, "lost-ack-" + name)
            delivered[path] = try deliverySummary(x, receipts: true)
        }
        #expect(delivered["owner"] == delivered["producer"], "\(when): history differs\n owner    \(delivered["owner"] ?? "-")\n producer \(delivered["producer"] ?? "-")")
    }

    /// R2-F2-N4: an in-process begin/recover on a global lineage (which always
    /// has lifecycle state) is refused before any command or root.
    @Test("Begin/recover on day 2 refuses before a command", arguments: ["ask", "auto"])
    func globalBeginOrRecoverDay2(_ variant: String) throws {
        let x = try Rig(bundle: "com.example.other"); defer { x.close() }
        try x.policy(variant == "ask" ? .askFirst : .automatic)
        for minute in [610, 640, 660, 1020] { try x.at(minute); x.producer.reconcile() }
        try at2(x, 570)
        let before = try x.f.bytes()
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try x.f.owner.beginOrRecover() }
        #expect(try x.f.bytes() == before)
        x.producer.reconcile(); try at2(x, 615); x.producer.reconcile()
        try requireGlobalTerminal(x, "recover-" + variant)
        try x.readers("recover-day2-" + variant)
    }

    /// Recorded history and source state that must not depend on whether the
    /// owner or the attached producer delivered the lifecycle facts. Pass
    /// `receipts: false` only where the two paths legitimately partition
    /// commits differently (see the callers).
    func deliverySummary(_ x: Rig, receipts: Bool) throws -> String {
        let snapshot = try x.snapshot(), start = try SelectedDayPlanTime.instant(on: x.f.first, minute: 0, in: x.f.zone)
        let minute = { (date: Date?) in date.map { String(Int($0.timeIntervalSince(start) / 60)) } ?? "open" }
        let actuals = snapshot.actualIntervals.sorted { $0.startedAt < $1.startedAt }.map { "\($0.kind)@\(minute($0.startedAt))-\(minute($0.endedAt))" }
        return "actuals=\(actuals) lifecycleIntervals=\(snapshot.lifecycleIntervals.count) mode=\(String(describing: try x.audit().latest.lifecycleState?.mode)) queued=\(x.life.queuedFactsForTesting.count)"
            + (receipts ? " receipts=\(snapshot.actionReceipts.count)" : "")
    }

    func jump(_ x: Rig, to next: Date) {
        x.f.clock.seconds += next.timeIntervalSince(x.f.clock.now); x.f.clock.now = next
    }

    struct GlobalTerminalSummary: Equatable, CustomStringConvertible {
        let state: M3NativeAskProducer.State
        let actuals: [String]
        let pendings: [String]
        let claims: Int
        var description: String { "state=\(state) claims=\(claims)\n actuals=\(actuals)\n pendings=\(pendings)" }
    }

    /// `owedEnd`: coverage ran out before the owed day-1 17:00 end could be
    /// recorded (pre-existing exhaustion past the horizon, R2-F2-C6), so the
    /// one day-1 Actual open before 17:00 stays open; everything else holds.
    @discardableResult
    func requireGlobalTerminal(_ x: Rig, _ name: String, owedEnd: Bool = false) throws -> GlobalTerminalSummary {
        let snapshot = try x.snapshot()
        let dayStart = try SelectedDayPlanTime.instant(on: x.f.first, minute: 540, in: x.f.zone)
        let dayEnd = try SelectedDayPlanTime.instant(on: x.f.first, minute: 1020, in: x.f.zone)
        let second = try SelectedDayPlanTime.instant(on: x.f.second, minute: 0, in: x.f.zone)
        let secondDay = Set(snapshot.plannedOccurrences.filter { $0.startsAt >= second }.map(\.occurrenceID))
        #expect(!secondDay.isEmpty, "\(name): fixture must plan day 2")
        let pendings = try snapshot.actionEvents.filter { $0.kind == M3PendingPayload.eventKind }.map { try M3NativeWire.decode(M3PendingPayload.self, #require($0.payload)) }
        let claims = try M3NativeAskEpisode.claims(snapshot)
        // Terminal: no day-2 Pending, Actual, Automatic start or delivery claim.
        if owedEnd {
            let open = snapshot.actualIntervals.filter { $0.endedAt == nil }
            #expect(open.count == 1 && open.allSatisfy { $0.startedAt < dayEnd } && M3NativeAskEpisode.current(snapshot).map { $0.startedAt < dayEnd } == true, "\(name): owed end: open Actuals \(open.map(\.startedAt))")
            #expect(snapshot.actualIntervals.allSatisfy { $0.startedAt < dayEnd && ($0.endedAt.map { $0 <= dayEnd } ?? true) }, "\(name): Actual beyond day-1 tracking end")
        } else {
            #expect(snapshot.runtime?.activeExecutionID == nil && M3NativeAskEpisode.current(snapshot) == nil, "\(name): open Actual \(String(describing: M3NativeAskEpisode.current(snapshot)))")
            #expect(snapshot.actualIntervals.allSatisfy { $0.startedAt < dayEnd && ($0.endedAt.map { $0 <= dayEnd } ?? false) }, "\(name): Actual beyond day-1 tracking end")
        }
        #expect(snapshot.actualIntervals.allSatisfy { $0.plannedOccurrenceID.map { !secondDay.contains($0) } ?? true }, "\(name): day-2 Actual")
        #expect(pendings.allSatisfy { !secondDay.contains($0.occurrenceID) && $0.createdAt < dayEnd }, "\(name): day-2 Pending")
        #expect(try M3NativeAskEpisode.pending(snapshot)?.status != .awaitingDecision, "\(name): Pending still awaiting")
        #expect(claims.allSatisfy { !secondDay.contains($0.occurrenceID) }, "\(name): day-2 delivery claim")
        // Same producer/owner state as the day-1 tracking-end terminal.
        #expect(x.producer.state == .needsCoverage, "\(name): producer \(x.producer.state)")
        #expect(x.producer.nextWake == nil && x.scheduler.activeCount == 0, "\(name): wake installed")
        #expect(x.f.owner.unacknowledgedCommand == nil, "\(name): frozen command")
        let minutes = { (date: Date) in Int(date.timeIntervalSince(dayStart) / 60) }
        return .init(state: x.producer.state,
            actuals: snapshot.actualIntervals.sorted { $0.startedAt < $1.startedAt }.map { "\($0.kind)@\(minutes($0.startedAt))-\($0.endedAt.map(minutes).map(String.init) ?? "open")" },
            pendings: pendings.map { "\($0.status)@\(minutes($0.createdAt))/\(minutes($0.updatedAt))" },
            claims: claims.count)
    }

    func at2(_ x: Rig, _ minute: Int) throws {
        let next = try SelectedDayPlanTime.instant(on: x.f.second, minute: minute, in: x.f.zone)
        x.f.clock.seconds += next.timeIntervalSince(x.f.clock.now); x.f.clock.now = next
    }
}
#endif
