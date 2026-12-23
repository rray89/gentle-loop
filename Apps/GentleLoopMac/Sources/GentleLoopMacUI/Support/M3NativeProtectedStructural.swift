import Foundation
import GentleLoopCore

extension M3NativeProtectedRest {
    static func initial(origin: M3NativeSessionOrigin, snapshot: M3DataSnapshot) -> M3NativeProtectedEffects {
        let edges = origin.coverage.days.flatMap { day -> [Date] in
            (day.workday.map { [$0.startsAt, $0.endsAt] } ?? []) + day.occurrences.flatMap { [$0.startsAt, $0.endsAt] }
        }
        return .init(state: .init(source: nil, episode: nil, waiting: true, freshBootstrap: true,
            bootstrapFrontier: edges.filter { $0 > origin.coverage.startsAt }.min()), events: [])
    }
    /// A structural child precedes the independently owned interruption/cleanup.
    static func structural(command: M3NativeSessionCommand, origin: M3NativeSessionOrigin,
                           before: M3DataSnapshot, after: M3DataSnapshot, prior: M3NativeSessionCommit,
                           context: M3NativeReceiptAuthority.ReplayContext, points: [M3NativeRetiredPoint],
                           lifecycleChild: M3NativeLifecycleChild?, lifecycleReceipt: M3ActionReceipt?) throws -> Result {
        guard let enrollment = context.effectiveProtection, var state = context.protection else {
            throw M3NativeSessionError.invalidAuthority
        }
        var b = ProtectedBuilder(command: command, origin: origin, before: before, prior: prior,
            context: context, state: state, enrollment: enrollment)
        b.base.snapshot = after; b.base.points = points
        let receipt: M3ActionReceipt
        if let lifecycleChild, let lifecycleReceipt {
            b.base.steps = [.lifecycle(lifecycleChild)]; receipt = lifecycleReceipt
        } else {
            let operationID = M3NativeWire.id(command.operationID, "protected-base")
            let child = M3NativeProtectedBaseChild(format: "m3-native-protected-rest-base", operationID: operationID,
                parentOperationID: command.operationID, expectedRevision: before.runtime!.sessionRevision,
                beforeDigest: try M3NativeReceiptAuthority.stateDigest(before), afterDigest: try M3NativeReceiptAuthority.stateDigest(after))
            b.base.steps = [.protectedBase(child)]
            receipt = .init(operationID: operationID, requestData: try M3NativeWire.encode(child),
                resultData: try M3NativeWire.encode(M3NativeDiagnosticReceipt(sessionRevision: after.runtime!.sessionRevision,
                    eventID: command.frameID)))
        }
        b.base.children = [receipt]; b.base.owners = [receipt.operationID]
        b.base.snapshot = M3NativeReceiptAuthority.changing(after, receipts: before.actionReceipts + [receipt])
        b.base.prefixes[receipt.operationID] = b.base.snapshot
        if let request = command.frontmostRequest, !command.isLifecycleBaseline {
            state.source = try source(request, command: command, enrollment: enrollment,
                prior: state.source, sessionID: prior.marker.sessionID,
                lifecycleFacts: command.lifecycleRequest?.facts ?? [], interactive: prior.lifecycleState?.mode == .interactive)
        }
        let barriers = command.lifecycleRequest?.facts.filter { !$0.added.isEmpty || $0.interactivity == .unproved } ?? []
        if let barrier = barriers.first?.observed.wallTime,
           let at = state.source?.latchAt?.wallTime, at >= barrier {
            state.source?.latch = context.protection?.source?.latch
            state.source?.causalFactID = context.protection?.source?.causalFactID
            state.source?.latchAt = context.protection?.source?.latchAt
        }
        state.source?.run = nil; state.source?.category = .unavailable
        state.waiting = true
        b.state = state
        if let episode = state.episode {
            if let p = try M3NativeAskEpisode.pending(b.base.snapshot), p.status == .awaitingDecision,
               p.generationID == episode.pendingGenerationID,
               let cleanup = try M3NativeAskEpisode.cleanup(command: command, prior: prior, snapshot: b.base.snapshot) {
                try b.pending(p, reason: .interrupted, episode: episode, at: cleanup.boundary,
                    interruptCause: cleanup.classification)
            }
            b.state.episode = nil
        } else if prior.askProfile == M3NativeAskEpisode.profile || context.globalPolicy != nil,
                  let cleanup = try M3NativeAskEpisode.cleanup(command: command, prior: prior, snapshot: b.base.snapshot) {
            let event = M3ActionEvent(eventID: cleanup.eventID, idempotencyKey: cleanup.eventID,
                occurredAt: cleanup.boundary, kind: M3PendingPayload.eventKind,
                payload: try M3NativeWire.encode(cleanup.replacement))
            b.cleanup = cleanup; b.base.steps.append(.cleanup(cleanup))
            b.base.append(.init(operationID: cleanup.operationID, requestData: try M3NativeWire.encode(cleanup),
                resultData: try M3NativeWire.encode(M3NativeDiagnosticReceipt(sessionRevision: cleanup.sessionRevision,
                    eventID: cleanup.eventID))), ownedEvents: [event])
        }
        try b.recordState("source-barrier")
        return b.result()
    }
}
