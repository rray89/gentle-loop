import Foundation
import GentleLoopCore

extension M3NativeProtectedSettings {
    struct Derivation {
        let protected: M3NativeProtectedRest.Result
        let child: M3NativeProtectedSettingsChild
        let lifecycleChild: M3NativeLifecycleChild?
        let lifecycle: M3NativeLifecycleEffects?
    }
    static func derive(command c: M3NativeSessionCommand, origin: M3NativeSessionOrigin,
                       before: M3DataSnapshot, prior: M3NativeSessionCommit,
                       context: M3NativeReceiptAuthority.ReplayContext) throws -> Derivation {
        guard case let .protectedSettings(change) = c.operation,
              let bytes = before.runtime?.configuration, let lifecycle = prior.lifecycleState,
              let request = c.lifecycleRequest, request.registration == lifecycle.registration,
              c.reading.wallTime < origin.coverage.endsAt,
              // R2-F2-N3b: the open Actual's Workday has not ended, matching
              // the execution-policy derive.
              M3NativeAskEpisode.current(before)?.workdaySnapshot.map({ c.reading.wallTime < $0.endsAt }) ?? true,
              // R2-F2-N3: replay itself refuses a list save at
              // or after the global tracking end, as for a policy save (G1).
              !context.globalTrackingEnded(before, at: c.reading.wallTime),
              let handover = c.settingsHandover else { throw M3NativeSessionError.invalidAuthority }
        let mode = try mode(origin, prior: prior)
        let generation = context.settingsGeneration
        if !context.hasAuthoredConfiguration {
            guard change.baselineConfiguration == bytes, M3NativeWire.digest(bytes) == origin.configurationDigest else {
                throw M3NativeSessionError.invalidJournal
            }
        } else { guard change.baselineConfiguration == nil else { throw M3NativeSessionError.invalidJournal } }
        guard let after = try successor(change, configuration: bytes, generation: generation) else { throw M3NativeSessionError.unsupportedMutation }
        let next = try M3NativeEffectiveProtectedAuthority(origin: origin, configuration: after, mode: mode, generation: c.operationID)
        guard handover.registration == M3NativeProtectedSettingsHandover.registration(operationID: c.operationID,
                  root: c.root, scope: c.executorScope, process: c.process, session: lifecycle.sessionID,
                  clockScope: c.reading.continuousTime.scopeID, digest: next.selectedDigest),
              handover.baseline.eventID == M3NativeWire.id(c.operationID, "protected-settings-baseline"),
              handover.baseline.firstSequence == 1, handover.baseline.sequence == 1, handover.baseline.baseline,
              handover.baseline.firstObserved == c.reading, handover.baseline.observed == c.reading,
              handover.baseline.firstBundleID == handover.baseline.bundleID else { throw M3NativeSessionError.invalidJournal }
        try M3NativeProtectedRest.qualifyPolicies(before, enrollment: next,
            from: min(prior.checkpoint.at, M3NativeAskEpisode.current(before)?.startedAt ?? prior.checkpoint.at), through: c.reading.wallTime, context: context)
        let previous = context.protection ?? .init(source: nil, episode: nil, waiting: true, freshBootstrap: false)
        var b = M3NativeProtectedRest.ProtectedBuilder(command: c, origin: origin, before: before,
            prior: prior, context: context, state: previous, enrollment: context.effectiveProtection ?? next)
        var lifeChild: M3NativeLifecycleChild?, lifeEffects: M3NativeLifecycleEffects?
        if !request.facts.isEmpty {
            let d = try M3NativeLifecycleKernel.derive(c, origin: origin, before: before, prior: prior, context: context)
            let prefix = M3NativeReceiptAuthority.changing(before, actual: d.actual, lifecycle: d.lifecycle,
                revision: before.runtime!.sessionRevision + 1)
            let child = M3NativeLifecycleChild(format: "m3-native-session-lifecycle-child", version: 1,
                operationID: M3NativeWire.id(c.operationID, "lifecycle-child"), parentOperationID: c.operationID,
                requestDigest: try M3NativeWire.digest(c), beforeDigest: try M3NativeReceiptAuthority.stateDigest(before),
                afterDigest: try M3NativeReceiptAuthority.stateDigest(prefix))
            let receipt = M3ActionReceipt(operationID: child.operationID, requestData: try M3NativeWire.encode(child),
                resultData: try M3NativeWire.encode(M3NativeLifecycleChildResult(revision: prefix.runtime!.sessionRevision,
                    state: d.effects.state, activeExecutionID: prefix.runtime!.activeExecutionID)))
            b.base.snapshot = M3NativeReceiptAuthority.changing(prefix, receipts: prefix.actionReceipts + [receipt])
            b.base.steps.append(.lifecycle(child)); b.base.children.append(receipt); b.base.owners.append(child.operationID)
            b.base.prefixes[child.operationID] = b.base.snapshot; b.base.points = d.points
            lifeChild = child; lifeEffects = d.effects
        }
        let interactive = lifeEffects?.state.mode == .interactive || (lifeEffects == nil && lifecycle.mode == .interactive)
        var oldSource: M3NativeFrontmostState?
        if let old = context.effectiveProtection {
            guard let oldRequest = c.frontmostRequest else { throw M3NativeSessionError.invalidAuthority }
            oldSource = try M3NativeProtectedRest.source(oldRequest, command: c, enrollment: old,
                prior: previous.source, sessionID: lifecycle.sessionID, lifecycleFacts: request.facts,
                interactive: lifecycle.mode == .interactive)
        } else { guard c.frontmostRequest == nil, previous.source == nil else { throw M3NativeSessionError.invalidAuthority } }
        b.state.source = oldSource
        let barriers = request.facts.filter { !$0.added.isEmpty || $0.interactivity == .unproved }
        if !barriers.isEmpty || !interactive {
            b.state.source?.run = nil
            if let episode = b.state.episode, let p = try M3NativeAskEpisode.pending(b.base.snapshot),
               p.status == .awaitingDecision, p.generationID == episode.pendingGenerationID,
               let cleanup = try M3NativeAskEpisode.cleanup(command: c, prior: prior, snapshot: b.base.snapshot) {
                try b.pending(p, reason: .interrupted, episode: episode, at: cleanup.boundary, interruptCause: cleanup.classification)
            } else if let cleanup = try M3NativeAskEpisode.cleanup(command: c, prior: prior, snapshot: b.base.snapshot) {
                let event = M3ActionEvent(eventID: cleanup.eventID, idempotencyKey: cleanup.eventID, occurredAt: cleanup.boundary,
                    kind: M3PendingPayload.eventKind, payload: try M3NativeWire.encode(cleanup.replacement))
                b.cleanup = cleanup; b.base.steps.append(.cleanup(cleanup))
                b.base.append(.init(operationID: cleanup.operationID, requestData: try M3NativeWire.encode(cleanup),
                    resultData: try M3NativeWire.encode(M3NativeDiagnosticReceipt(sessionRevision: cleanup.sessionRevision,
                        eventID: cleanup.eventID))), ownedEvents: [event])
            }
            b.state.episode = nil
        } else if let episode = b.state.episode {
            let edge = M3NativeProtectedRest.resolution(episode, in: b.base.snapshot)
            if edge < c.reading.wallTime {
                guard edge >= prior.checkpoint.at else { throw M3NativeSessionError.clockBeforeEvidence }
                try b.resolve(episode, at: edge)
                if b.base.actual?.executionID == episode.origin.executionID, episode.origin.kind == .focus,
                   b.base.snapshot.plannedOccurrences.contains(where: { $0.kind == .focus && $0.startsAt == edge }) {
                    try b.transition(nil, at: edge)
                }
            }
        }
        let child = M3NativeProtectedSettingsChild(format: "m3-native-protected-rest-settings-child",
            operationID: M3NativeWire.id(c.operationID, "protected-settings-child"), parentOperationID: c.operationID,
            frameID: c.frameID, eventID: M3NativeWire.id(c.operationID, "protected-settings-event"),
            expectedSessionRevision: b.base.snapshot.runtime!.sessionRevision,
            expectedConfigurationRevision: change.expectedConfigurationRevision,
            beforeConfiguration: bytes, afterConfiguration: after, beforeDigest: M3NativeWire.digest(bytes),
            afterDigest: M3NativeWire.digest(after), reading: c.reading, handover: handover)
        let event = M3ActionEvent(eventID: child.eventID, idempotencyKey: child.eventID, occurredAt: c.reading.wallTime,
            kind: M3NativeProtectedSettingsChild.eventKind, payload: try M3NativeWire.encode(child))
        b.base.snapshot = M3NativeReceiptAuthority.changing(b.base.snapshot, configuration: after)
        b.base.steps.append(.protectedSettings(child))
        b.base.append(.init(operationID: child.operationID, requestData: try M3NativeWire.encode(child),
            resultData: try M3NativeWire.encode(M3NativeDiagnosticReceipt(sessionRevision: child.sessionRevision, eventID: child.eventID))), ownedEvents: [event])
        var cut = try M3NativeProtectedRest.source(handover.request, command: c, enrollment: next,
            prior: oldSource, sessionID: lifecycle.sessionID, interactive: interactive)
        // A bridge keeps only previously validated continuous other evidence.
        // Its new registration coordinates begin at this one cut baseline.
        if interactive, request.facts.isEmpty, let old = context.effectiveProtection,
           let state = oldSource, let run = state.run, state.latch != nil,
           state.category == .other, M3NativeFrontmostCategory.classify(handover.baseline.bundleID, enrollment: old) == .other,
           cut.category == .other, run.start.continuousTime.scopeID == c.reading.continuousTime.scopeID,
           run.tail.wallTime <= c.reading.wallTime, run.tail.continuousTime.seconds <= c.reading.continuousTime.seconds {
            cut.run = .init(id: run.id, precedingFactID: run.precedingFactID, start: run.start, tail: c.reading,
                firstSequence: 1, sequence: 1, firstEpoch: 2, epoch: 2)
            if cut.run!.elapsed() { cut.latch = nil; cut.causalFactID = nil; cut.latchAt = nil }
        }
        if !interactive { cut.category = .unavailable; cut.run = nil }
        b.enrollment = next; b.state.source = cut; b.state.waiting = !interactive || cut.category == .unavailable
        b.state.freshBootstrap = false; b.state.bootstrapFrontier = nil
        try b.recordState("settings-handover")
        if interactive { try b.reconcile() }
        try M3NativeProtectedRest.requireWinners(b.base.snapshot, context: context)
        return .init(protected: b.result(), child: child, lifecycleChild: lifeChild, lifecycle: lifeEffects)
    }
}
