#if DEBUG
import CoreData
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native session engine private authority", .serialized) @MainActor
struct M3NativeSessionEngineTests {
    @Test("Repair: owed daily close refuses late clean and next-day manual without changing bytes or IDs", arguments: ["lateClean", "nextFocus", "nextRest", "offHoursClean", "offHoursNextFocus", "offHoursNextRest"])
    func repairLateClose(mode: String) throws {
        let offHours = mode.hasPrefix("offHours")
        let f = try NativeSessionFixture(startMinute: offHours ? 990 : 1410,
            workdayStart: offHours ? 540 : 0, workdayEnd: offHours ? 1020 : 1440)
        defer { f.close() }
        let initial = try f.owner.beginOrRecover(), proof = try #require(initial.proof)
        let old = try #require(initial.snapshot.actualIntervals.first { $0.endedAt == nil })
        let workday = try #require(old.workdaySnapshot)
        let clean = mode == "lateClean" || mode == "offHoursClean"
        f.clock.now = clean ? workday.endsAt.addingTimeInterval(60)
            : try SelectedDayPlanTime.instant(on: f.second, minute: offHours ? 541 : 1, in: f.zone)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        #expect(throws: M3NativeSessionError.unsupportedMutation) {
            if clean { _ = try f.owner.cleanClose() }
            else { _ = try f.owner.transitionActual(mode.lowercased().contains("focus") ? .manualFocus : .manualRest) }
        }
        let command = try #require(f.owner.unacknowledgedCommand)
        #expect(command.reading == f.clock.read())
        #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try f.owner.retry() }
        #expect(throws: M3NativeSessionError.expiredCommand) { _ = try f.owner.beginOrRecover() }
        #expect(f.owner.unacknowledgedCommand == command)
        #expect(try f.repository.loadSnapshot() == before && f.bytes() == bytes)
        #expect(try !proof.admits(snapshot: before, storeURL: f.repository.storeURL))
        try f.recordPreservation(before, bytes: bytes, name: "repair-owed-close-\(mode)", command: command)
        try f.repository.validate()
    }

    @Test("Repair: positive, exact-end and B02-then-manual/clean closes stay supported", arguments: [false, true], ["withinClean", "exactClean", "exactLeave", "boundaryManualClean"])
    func repairSupportedClose(offHours: Bool, mode: String) throws {
        let f = try NativeSessionFixture(startMinute: offHours ? 990 : 1410,
            workdayStart: offHours ? 540 : 0, workdayEnd: offHours ? 1020 : 1440)
        defer { f.close() }
        let initial = try f.owner.beginOrRecover()
        let old = try #require(initial.snapshot.actualIntervals.first { $0.endedAt == nil })
        let w = try #require(old.workdaySnapshot)
        let final: M3NativeSessionOwner.Publication
        switch mode {
        case "withinClean":
            f.clock.now = f.clock.now.addingTimeInterval(60)
            final = try f.owner.cleanClose()
        case "exactClean":
            f.clock.now = w.endsAt
            final = try f.owner.cleanClose()
        case "exactLeave":
            f.clock.now = w.endsAt
            final = try f.owner.transitionActual(.leaveTracking)
        default:
            f.clock.now = try SelectedDayPlanTime.instant(on: f.second, minute: offHours ? 540 : 0, in: f.zone)
            let b02 = try f.owner.advanceAutomaticBoundary()
            #expect(b02.snapshot.actualIntervals.first { $0.executionID == old.executionID }?.endedAt == w.endsAt)
            #expect(b02.proof != nil)
            f.clock.now = f.clock.now.addingTimeInterval(60)
            let manual = try f.owner.transitionActual(.manualRest)
            #expect(manual.snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == .rest)
            f.clock.now = f.clock.now.addingTimeInterval(60)
            final = try f.owner.cleanClose()
        }
        #expect(final.snapshot.runtime?.activeExecutionID == nil)
        let closed = try #require(final.snapshot.actualIntervals.first { $0.executionID == old.executionID })
        #expect(try #require(closed.endedAt) > old.startedAt)
        #expect(closed.endedAt! <= w.endsAt)
        #expect(final.snapshot.actualIntervals.allSatisfy {
            guard let end = $0.endedAt, let day = $0.workdaySnapshot else { return false }
            return $0.startedAt >= day.startsAt && end <= day.endsAt && end > $0.startedAt
        })
        _ = try #require(try M3NativeReceiptAuthority.audit(final.snapshot))
        try f.repository.validate()
        try f.record(final.snapshot, name: "repair-supported-\(offHours)-\(mode)")
    }

    @Test("Repair: next-day recovery closes only at prior checkpoint and keeps off-hours out of gaps", arguments: [false, true])
    func repairRecoveryBound(clean: Bool) throws {
        let f = try NativeSessionFixture(startMinute: 990, workdayStart: 540, workdayEnd: 1020)
        defer { f.close() }
        let initial = try f.owner.beginOrRecover()
        let old = try #require(initial.snapshot.actualIntervals.first)
        f.clock.now = f.clock.now.addingTimeInterval(60)
        let prior = clean ? try f.owner.cleanClose() : try f.owner.transitionActual(.manualRest)
        let checkpoint = f.clock.now
        let current = try SelectedDayPlanTime.instant(on: f.second, minute: 541, in: f.zone)
        let peer = try M3NativeSessionOwner(admission: f.admission, repository: f.repository)
        let peerClock = NativeSessionClock(current)
        peer.holdClockForTesting { peerClock.read() }
        let recovered = try peer.beginOrRecover()
        #expect(recovered.snapshot.actualIntervals.first { $0.executionID == old.executionID }?.endedAt == checkpoint)
        let gaps = recovered.snapshot.actualIntervals.filter { $0.kind == (clean ? .unavailable : .unknown) }
        #expect(gaps.count == 2)
        #expect(gaps.allSatisfy {
            guard let end = $0.endedAt, let w = $0.workdaySnapshot else { return false }
            return $0.startedAt >= w.startsAt && end <= w.endsAt && end > $0.startedAt
        })
        #expect(gaps.contains { $0.startedAt == checkpoint && $0.endedAt == old.workdaySnapshot?.endsAt })
        #expect(gaps.contains { $0.endedAt == current })
        if !clean {
            let open = try #require(prior.snapshot.actualIntervals.first { $0.endedAt == nil })
            #expect(recovered.receipt?.effects.retiredPoints.first?.original == open)
            #expect(recovered.receipt?.effects.retiredPoints.first?.at == checkpoint)
        }
        try f.repository.validate()
        try f.record(recovered.snapshot, name: "repair-recovery-\(clean)")
    }

    @Test("Repair: shared readers reject independently reproduced out-of-workday lineages",
          .enabled(if: ProcessInfo.processInfo.environment["GL_NATIVE_SESSION_REPAIR_BAD_LINEAGE_ROOT"] != nil),
          arguments: ["cleanExit", "manualRest"])
    func repairBadLineage(operation: String) throws {
        // Review artifacts are an explicit private-run input, not a prerequisite
        // for ordinary repository tests or a source of persisted authority.
        let root = try #require(ProcessInfo.processInfo.environment["GL_NATIVE_SESSION_REPAIR_BAD_LINEAGE_ROOT"])
        #expect(root.hasPrefix("/private/tmp/gl-native-session-independent-"))
        let path = URL(fileURLWithPath: root).appending(path: "late-\(operation).json")
        let s = try M3NativeWire.decode(M3DataSnapshot.self, Data(contentsOf: path))
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(s) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(s) }
        let reading = ClockReading(wallTime: s.actionEvents.map(\.occurredAt).max()!, continuousTime: .init(scopeID: UUID(), seconds: 1))
        if case .blocked = M3NativeRecoveryReader.advice(for: s, at: reading) {} else { Issue.record("Late-close lineage admitted") }
        #expect(throws: (any Error).self) { _ = try M3RetentionSupportedAuthority.inspect(s, cutoff: reading.wallTime, phase: .beforeClear) }
        let originEvent = try #require(s.actionEvents.first { $0.kind == M3NativeWire.originKind })
        let origin = try M3NativeWire.decode(M3NativeSessionOrigin.self, #require(originEvent.payload))
        let url = URL(fileURLWithPath: "/private/tmp/native-repair-value-only.sqlite")
        let context = M3NativeDayBoundaryContext(storeURL: url, deviceID: s.runtime!.deviceID,
            generation: origin.lineageID, mode: .normalRunning, policy: .authorizedAutomatic(UUID()),
            topology: .asymmetric, retryDelay: .oneMinute, coverage: try .persisted(origin, configuration: s.runtime!.configuration))
        #expect(throws: (any Error).self) { _ = try M3NativeDayBoundarySource.observe(snapshot: s, reading: reading, storeURL: url, context: context) }
    }

    @Test("Repair: post-save clock freshly qualifies publication and exact lost ACK", arguments: ["horizon", "rollback", "scope"], [false, true])
    func repairPostSaveClock(mode: String, lostACK: Bool) throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        _ = try f.owner.beginOrRecover()
        f.clock.now = f.midnight
        _ = try f.owner.advanceAutomaticBoundary()
        f.clock.now = f.end.addingTimeInterval(-1)
        let captured = f.clock.read()
        let changed = ClockReading(wallTime: mode == "horizon" ? f.end.addingTimeInterval(1)
            : (mode == "rollback" ? captured.wallTime.addingTimeInterval(-60) : captured.wallTime),
            continuousTime: .init(scopeID: mode == "scope" ? UUID() : captured.continuousTime.scopeID,
                seconds: captured.continuousTime.seconds + 1))
        let box = NativeSessionSaveClock(captured)
        f.owner.holdClockForTesting { box.read() }
        let observer = NotificationCenter.default.addObserver(forName: NSManagedObjectContext.willSaveObjectsNotification, object: nil, queue: nil) { _ in
            box.changeOnce(to: changed)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let publication: M3NativeSessionOwner.Publication
        if lostACK {
            f.repository.failNativeSessionForTesting(.afterCommit)
            #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.transitionActual(.manualRest) }
            let c = try #require(f.owner.unacknowledgedCommand)
            #expect(c.reading == captured)
            let committed = try f.repository.loadSnapshot(), bytes = try f.bytes()
            // The durable replay sees an initially valid reading. Its separate
            // publication observation then sees the post-save discontinuity.
            box.restoreForRetry(captured, followedBy: changed)
            publication = try f.owner.retry()
            #expect(publication.receipt?.operationID == c.operationID && publication.receipt?.commitID == c.frameID)
            #expect(publication.snapshot == committed && f.owner.unacknowledgedCommand == nil)
            #expect(try f.bytes() == bytes)
            try f.recordPreservation(committed, bytes: bytes, name: "repair-save-ack-\(mode)", command: c)
        } else { publication = try f.owner.transitionActual(.manualRest) }
        #expect(box.changes == 1 && box.reads >= (lostACK ? 3 : 2))
        let receipt = try #require(publication.receipt)
        let audit = try #require(try M3NativeReceiptAuthority.audit(publication.snapshot))
        #expect(audit.latest.command.operationID == receipt.operationID && audit.latest.command.frameID == receipt.commitID)
        #expect(audit.latest.command.reading == captured && audit.latest.checkpoint.at == captured.wallTime)
        #expect(publication.snapshot.runtime?.sessionRevision == 4)
        #expect(publication.proof == nil)
        #expect(publication.coverageExhausted == (mode == "horizon"))
        #expect(f.owner.unacknowledgedCommand == nil)
        let bytes = try f.bytes()
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.transitionActual(.manualFocus) }
        #expect(f.owner.unacknowledgedCommand == nil)
        #expect(try f.repository.loadSnapshot() == publication.snapshot && f.bytes() == bytes)
        try f.recordPreservation(publication.snapshot, bytes: bytes, name: "repair-save-blocked-\(mode)-\(lostACK)")
        try f.record(publication.snapshot, name: "repair-save-\(mode)-\(lostACK)")
        let evidence = NativeSessionPublicationEvidence(mode: mode, lostACK: lostACK, captured: captured,
            postSave: box.read(), saveChanges: box.changes, clockReads: box.reads,
            receipt: receipt, proofIssued: publication.proof != nil, coverageExhausted: publication.coverageExhausted)
        let path = f.scope.directory.appending(path: "repair-publication-\(mode)-\(lostACK).json")
        try M3NativeWire.encode(evidence).write(to: path)
        print("NATIVE_PUBLICATION_EVIDENCE:\(path.path)")
        try f.repository.validate()
    }

    @Test("Genuine A19 genesis persists one origin/frame/root and current-time no-Ask", arguments: [SelectedDayPlanBlockKind.focus, .rest])
    func genesis(kind: SelectedDayPlanBlockKind) throws {
        let f = try NativeSessionFixture(kind: kind, policy: .askFirst)
        defer { f.close() }
        let before = try f.repository.loadSnapshot()
        let p = try f.owner.beginOrRecover()
        let a = try #require(p.snapshot.actualIntervals.first)
        let audit = try #require(try M3NativeReceiptAuthority.audit(p.snapshot))
        #expect(a.kind == (kind == .focus ? .focus : .rest))
        #expect(a.startedAt == f.clock.now && a.endedAt == nil)
        #expect(audit.latest.checkpoint.openExecutionID == a.executionID)
        #expect(audit.latest.marker.state == .running)
        #expect(p.snapshot.actionEvents.count == 2 && p.snapshot.actionReceipts.count == 1)
        #expect(p.snapshot.runtime?.sessionRevision == 1)
        let receipt = try #require(p.receipt)
        #expect(audit.revisionOwners == [1: receipt.operationID])
        #expect(p.snapshot.plannedOccurrences == before.plannedOccurrences)
        #expect(try #require(p.proof).admits(snapshot: p.snapshot, storeURL: f.repository.storeURL))
        #expect(M3NativeRecoveryReader.advice(for: p.snapshot, at: f.clock.read()) == .recoveryRequired)
        try f.repository.validate()
        try f.record(p.snapshot, name: "genesis-\(kind.rawValue)")
    }

    @Test("Pristine tracked-empty and disabled dates produce Idle or no Actual", arguments: [false, true])
    func empty(disabled: Bool) throws {
        let f = try NativeSessionFixture(plan: false, enabled: !disabled)
        defer { f.close() }
        let p = try f.owner.beginOrRecover()
        #expect(p.snapshot.actualIntervals.first?.kind == (disabled ? nil : .idle))
        #expect(p.snapshot.runtime?.activeExecutionID == p.snapshot.actualIntervals.first?.executionID)
        let coverage = try #require(try M3NativeReceiptAuthority.audit(p.snapshot)).origin.coverage
        #expect(coverage.days.count == 3)
        #expect(coverage.days.dropFirst().allSatisfy { ($0.workday == nil) == disabled })
        #expect(p.proof != nil)
        try f.repository.validate()
    }

    @Test("Actual child owns its revision; close remains positive and checkpoint is atomic")
    func actual() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        let start = try f.owner.beginOrRecover()
        let original = try #require(start.snapshot.actualIntervals.first)
        f.clock.now = f.clock.now.addingTimeInterval(60)
        let changed = try f.owner.transitionActual(.manualRest)
        let receipt = try #require(changed.receipt)
        #expect(receipt.effects.children.count == 1 && receipt.effects.revisionOwners.count == 1)
        #expect(receipt.effects.revisionOwners == receipt.effects.children.map(\.operationID))
        #expect(changed.snapshot.actualIntervals.first { $0.executionID == original.executionID }?.endedAt == f.clock.now)
        #expect(changed.snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == .rest)
        #expect(changed.snapshot.runtime?.sessionRevision == 2)
        f.clock.now = f.clock.now.addingTimeInterval(60)
        let ended = try f.owner.transitionActual(.endTemporary)
        #expect(ended.snapshot.actualIntervals.first { $0.endedAt == nil }?.kind == .idle)
        #expect(ended.snapshot.actualIntervals.allSatisfy { $0.endedAt == nil || $0.endedAt! > $0.startedAt })
        #expect(try #require(try M3NativeReceiptAuthority.audit(ended.snapshot)).latest.checkpoint.at == f.clock.now)
        try f.repository.validate()
    }

    @Test("Rollback preserves every store byte and frozen command", arguments: [CoreDataM3DataRepository.NativeSessionFault.beforeMutation, .afterChild, .beforeSave], ["genesis", "actual", "boundary", "clean"])
    func rollback(phase: CoreDataM3DataRepository.NativeSessionFault, operation: String) throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        if operation != "genesis" { _ = try f.owner.beginOrRecover() }
        f.clock.now = operation == "boundary" ? f.midnight : f.clock.now.addingTimeInterval(60)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        f.repository.failNativeSessionForTesting(phase)
        #expect(throws: M3NativeSessionError.injectedFailure) {
            switch operation {
            case "genesis": _ = try f.owner.beginOrRecover()
            case "boundary": _ = try f.owner.advanceAutomaticBoundary()
            case "clean": _ = try f.owner.cleanClose()
            default: _ = try f.owner.transitionActual(.manualRest)
            }
        }
        let command = try #require(f.owner.unacknowledgedCommand)
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try f.bytes() == bytes)
        try f.recordPreservation(before, bytes: bytes, name: "rollback-\(operation)-\(phase)", command: command)
        let retried = try f.owner.retry()
        #expect(retried.receipt?.operationID == command.operationID)
        #expect(retried.receipt?.commitID == command.frameID)
        #expect(retried.snapshot.runtime?.sessionRevision == before.runtime!.sessionRevision + (operation == "boundary" ? 2 : 1))
        #expect(f.owner.unacknowledgedCommand == nil)
        try f.repository.validate()
    }

    @Test("Expired uncommitted retry retains original IDs and blocks without replacement")
    func expired() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        let p = try f.owner.beginOrRecover(), proof = try #require(p.proof)
        f.clock.now = f.clock.now.addingTimeInterval(60)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        f.repository.failNativeSessionForTesting(.afterChild)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.transitionActual(.manualRest) }
        let original = try #require(f.owner.unacknowledgedCommand)
        f.clock.now = f.clock.now.addingTimeInterval(1)
        #expect(throws: M3NativeSessionError.expiredCommand) { _ = try f.owner.retry() }
        #expect(throws: M3NativeSessionError.expiredCommand) { _ = try f.owner.beginOrRecover() }
        #expect(f.owner.unacknowledgedCommand == original)
        #expect(try f.repository.loadSnapshot() == before && f.bytes() == bytes)
        #expect(try !proof.admits(snapshot: before, storeURL: f.repository.storeURL))
        try f.recordPreservation(before, bytes: bytes, name: "expired-uncommitted", command: original)
    }

    @Test("Lost ACK durable exact replay precedes freshness and publishes current authority")
    func lostAcknowledgement() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        _ = try f.owner.beginOrRecover()
        f.clock.now = f.clock.now.addingTimeInterval(60)
        f.repository.failNativeSessionForTesting(.afterCommit)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.transitionActual(.manualRest) }
        let c = try #require(f.owner.unacknowledgedCommand)
        let committed = try f.repository.loadSnapshot(), bytes = try f.bytes()
        f.clock.now = f.clock.now.addingTimeInterval(600)
        let replay = try f.owner.retry()
        #expect(replay.receipt?.operationID == c.operationID)
        #expect(replay.snapshot == committed)
        #expect(try f.bytes() == bytes)
        #expect(replay.proof != nil)
        let binding = try f.admission.bindNativeSession(repository: f.repository)
        let altered = try M3NativeSessionCommand(operationID: c.operationID, operation: .cleanExit, binding: binding,
            reading: f.clock.read(), snapshot: committed, audit: M3NativeReceiptAuthority.audit(committed))
        #expect(throws: M3NativeSessionError.duplicateOperation) {
            _ = try f.repository.applyNativeSession(altered, binding: binding, currentReading: f.clock.read())
        }
        #expect(try f.repository.loadSnapshot() == committed && f.bytes() == bytes)
        try f.recordPreservation(committed, bytes: bytes, name: "ack-exact", command: c)
    }

    @Test("Durable ACK survives invalid current clock without reissuing proof", arguments: ["horizon", "scope", "continuous", "invalid"])
    func oldAckClock(mode: String) throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        f.repository.failNativeSessionForTesting(.afterCommit)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.beginOrRecover() }
        let c = try #require(f.owner.unacknowledgedCommand)
        let committed = try f.repository.loadSnapshot(), bytes = try f.bytes()
        switch mode {
        case "horizon": f.clock.now = f.end.addingTimeInterval(1)
        case "scope": f.clock.scope = UUID()
        case "continuous": f.clock.seconds -= 1
        default: f.clock.seconds = .nan
        }
        let ack = try f.owner.retry()
        #expect(ack.receipt?.operationID == c.operationID && ack.proof == nil)
        #expect(f.owner.unacknowledgedCommand == nil)
        #expect(ack.snapshot == committed)
        #expect(try f.bytes() == bytes)
        try f.recordPreservation(committed, bytes: bytes, name: "ack-clock-\(mode)", command: c)
        if mode == "horizon" { #expect(ack.coverageExhausted) }
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.transitionActual(.manualRest) }
    }

    @Test("Old durable ACK cannot publish a different recovered session as owned")
    func oldAckNewSession() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        f.repository.failNativeSessionForTesting(.afterCommit)
        #expect(throws: M3NativeSessionError.injectedFailure) { _ = try f.owner.beginOrRecover() }
        let c = try #require(f.owner.unacknowledgedCommand)
        let peer = try M3NativeSessionOwner(admission: f.admission, repository: f.repository)
        let peerClock = NativeSessionClock(f.clock.now.addingTimeInterval(60))
        peer.holdClockForTesting { peerClock.read() }
        let recovered = try peer.beginOrRecover()
        f.clock.now = peerClock.now.addingTimeInterval(60)
        let old = try f.owner.retry()
        #expect(old.receipt?.operationID == c.operationID)
        #expect(old.snapshot == recovered.snapshot && old.proof == nil)
        #expect(old.receipt?.sessionID != recovered.receipt?.sessionID)
    }

    @Test("Same-instant genesis or B02 Start uses exact retiredPoint", arguments: [false, true])
    func retiredPoint(afterBoundary: Bool) throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        _ = try f.owner.beginOrRecover()
        if afterBoundary { f.clock.now = f.midnight; _ = try f.owner.advanceAutomaticBoundary() }
        let before = try f.repository.loadSnapshot()
        let old = try #require(before.actualIntervals.first { $0.endedAt == nil })
        let peer = try M3NativeSessionOwner(admission: f.admission, repository: f.repository)
        let read = NativeSessionClock(f.clock.now)
        peer.holdClockForTesting { read.read() }
        let recovered = try peer.beginOrRecover()
        let point = try #require(recovered.receipt?.effects.retiredPoints.first)
        #expect(point.original == old && point.at == old.startedAt)
        #expect(recovered.snapshot.actualIntervals.allSatisfy { $0.executionID != old.executionID })
        let audit = try #require(try M3NativeReceiptAuthority.audit(recovered.snapshot))
        #expect(audit.retiredPoints[old.executionID] == point)
        let prior = try #require(try M3NativeReceiptAuthority.audit(before))
        #expect(point.checkpointCommitID == prior.latest.command.frameID)
        if afterBoundary {
            #expect(before.actionReceipts.contains { $0.operationID == point.openingOperationID && !M3NativeWire.isRoot($0.requestData) })
        } else { #expect(M3NativeWire.isRoot(try #require(before.actionReceipts.first).requestData)) }
        try f.repository.validate()
        try f.record(recovered.snapshot, name: afterBoundary ? "retired-b02" : "retired-genesis")
    }

    @Test("Recovery closes positive known history at checkpoint and classifies only tracked gap", arguments: [false, true])
    func recovery(clean: Bool) throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        _ = try f.owner.beginOrRecover()
        f.clock.now = f.clock.now.addingTimeInterval(60)
        let checkpoint = clean ? try f.owner.cleanClose() : try f.owner.transitionActual(.manualRest)
        let cp = f.clock.now
        try f.reopen()
        f.clock = NativeSessionClock(cp.addingTimeInterval(600))
        f.attachClock()
        #expect(M3NativeRecoveryReader.advice(for: try f.repository.loadSnapshot(), at: f.clock.read()) == .recoveryRequired)
        let p = try f.owner.beginOrRecover()
        let gaps = p.snapshot.actualIntervals.filter { $0.kind == (clean ? .unavailable : .unknown) }
        #expect(gaps.count == 1 && gaps[0].startedAt == cp && gaps[0].endedAt == f.clock.now)
        #expect(gaps[0].plannedOccurrenceID == nil)
        #expect(p.snapshot.lifecycleIntervals.count == 1)
        #expect(p.snapshot.actualIntervals.first { $0.endedAt == nil }?.startedAt == f.clock.now)
        #expect(p.receipt?.sessionID != checkpoint.receipt?.sessionID)
        #expect(p.snapshot.actualIntervals.filter { $0.endedAt != nil }.allSatisfy { $0.endedAt! > $0.startedAt })
        try f.repository.validate()
    }

    @Test("Automatic B02 uses exact persisted override and distinct child revision owners", arguments: [Optional<SelectedDayPlanStartPolicy>.none, .some(.askFirst), .some(.automatic)])
    func b02(policy: SelectedDayPlanStartPolicy?) throws {
        let f = try NativeSessionFixture(policy: policy)
        defer { f.close() }
        _ = try f.owner.beginOrRecover()
        f.clock.now = f.midnight
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        if policy != .automatic {
            #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try f.owner.advanceAutomaticBoundary() }
            #expect(try f.repository.loadSnapshot() == before && f.bytes() == bytes)
            try f.recordPreservation(before, bytes: bytes, name: policy == nil ? "b02-nil-override" : "b02-ask-override", command: f.owner.unacknowledgedCommand)
            return
        }
        let p = try f.owner.advanceAutomaticBoundary(), r = try #require(p.receipt)
        #expect(r.effects.children.count == 3 && r.effects.revisionOwners.count == 2)
        #expect(Set(r.effects.revisionOwners).count == 2)
        #expect(p.snapshot.runtime?.sessionRevision == 3)
        #expect(r.effects.children.last?.operationID != r.operationID)
        #expect(p.snapshot.actualIntervals.first { $0.endedAt == nil }?.startedAt == f.midnight)
        let audit = try #require(try M3NativeReceiptAuthority.audit(p.snapshot))
        #expect(audit.revisionOwners.count == 3)
        #expect(audit.latest.checkpoint.storeRevision == 3)
        try f.repository.validate()
    }

    @Test("B02 tracked-empty entry and exact horizon close need no next override", arguments: [false, true])
    func terminal(empty: Bool) throws {
        let f = try NativeSessionFixture(plan: !empty)
        defer { f.close() }
        let begin = try f.owner.beginOrRecover(), proof = try #require(begin.proof)
        f.clock.now = f.midnight
        _ = try f.owner.advanceAutomaticBoundary()
        let live = try f.owner.currentPublication(), liveProof = try #require(live.proof)
        f.clock.now = f.end
        let terminal = try f.owner.advanceAutomaticBoundary()
        #expect(terminal.coverageExhausted && terminal.proof == nil)
        #expect(terminal.snapshot.runtime?.activeExecutionID == nil)
        #expect(try !proof.admits(snapshot: begin.snapshot, storeURL: f.repository.storeURL))
        #expect(try !liveProof.admits(snapshot: live.snapshot, storeURL: f.repository.storeURL))
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.transitionActual(.manualFocus) }
        try f.repository.validate()
    }

    @Test("Clean service closure revokes retained proof and supports exact point disposition")
    func cleanPoint() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        let p = try f.owner.beginOrRecover(), proof = try #require(p.proof)
        let closed = try f.owner.cleanClose()
        #expect(closed.proof == nil && closed.snapshot.actualIntervals.isEmpty)
        #expect(closed.receipt?.effects.retiredPoints.count == 1)
        #expect(try #require(try M3NativeReceiptAuthority.audit(closed.snapshot)).latest.marker.state == .cleanExit)
        #expect(try !proof.admits(snapshot: p.snapshot, storeURL: f.repository.storeURL))
        try f.repository.validate()
    }

    @Test("Reversed clocks, changed clock scope, negative continuous time and beyond horizon refuse", arguments: ["wall", "continuous", "scope", "negative", "horizon"])
    func invalidClock(mode: String) throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        _ = try f.owner.beginOrRecover()
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        switch mode {
        case "wall": f.clock.now = f.clock.now.addingTimeInterval(-1)
        case "continuous": f.clock.seconds -= 1
        case "scope": f.clock.scope = UUID()
        case "negative": f.clock.seconds = -1
        default: f.clock.now = f.end.addingTimeInterval(1)
        }
        #expect(throws: (any Error).self) { _ = try f.owner.transitionActual(.manualRest) }
        #expect(try f.repository.loadSnapshot() == before && f.bytes() == bytes)
    }

    @Test("Strict shared readers reject corrupted older/tail frames, unknown bytes and missing child/point", arguments: ["older", "tail", "unknown", "missingOrigin", "missingChild", "point", "duplicate", "lab", "pendingTerminal", "unknownReceipt", "missingPositiveActual", "backlink"])
    func corrupt(mode: String) throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        _ = try f.owner.beginOrRecover()
        f.clock.now = f.midnight
        _ = try f.owner.advanceAutomaticBoundary()
        let peer = try M3NativeSessionOwner(admission: f.admission, repository: f.repository)
        peer.holdClockForTesting { f.clock.read() }
        _ = try peer.beginOrRecover()
        let valid = try f.repository.loadSnapshot()
        var events = valid.actionEvents, receipts = valid.actionReceipts
        if mode == "missingOrigin" { events.removeAll { $0.kind == M3NativeWire.originKind } }
        else if mode == "missingChild" { receipts.removeAll { !M3NativeWire.isRoot($0.requestData) } }
        else if mode == "duplicate" { events.append(events[0]) }
        else if mode == "lab" || mode == "pendingTerminal" {
            let id = UUID()
            let payload = mode == "lab" ? Data("{}".utf8) : try M3NativeWire.encode(M3PendingPayload(
                generationID: UUID(), occurrenceID: valid.plannedOccurrences[0].occurrenceID,
                status: .closed, revision: 1, createdAt: f.clock.now, updatedAt: f.clock.now))
            events.append(.init(eventID: id, idempotencyKey: id, occurredAt: f.clock.now,
                kind: mode == "lab" ? "a17.lifecycle.marker.v1" : M3PendingPayload.eventKind, payload: payload))
        } else if mode == "unknownReceipt" {
            receipts.append(.init(operationID: UUID(), requestData: Data("{}".utf8), resultData: Data("{}".utf8)))
        } else if mode == "backlink" {
            let index = try #require(receipts.firstIndex { !M3NativeWire.isRoot($0.requestData) && !M3DayBoundaryAuthority.hasRequestFormatMarker(in: $0.requestData) })
            var object = try #require(try JSONSerialization.jsonObject(with: receipts[index].requestData) as? [String: Any])
            object["dayBoundaryOwner"] = UUID().uuidString
            receipts[index] = .init(operationID: receipts[index].operationID,
                requestData: try JSONSerialization.data(withJSONObject: object, options: .sortedKeys), resultData: receipts[index].resultData)
        } else if mode == "missingPositiveActual" { }
        else {
            let candidates = events.indices.filter { events[$0].kind == M3NativeWire.commitKind }
            let index = mode == "older" ? candidates[0] : candidates.last!
            var json = try #require(try JSONSerialization.jsonObject(with: events[index].payload!) as? [String: Any])
            if mode == "unknown" { json["unrecognizedAuthority"] = true }
            else if mode == "point" {
                let latest = try #require(try M3NativeReceiptAuthority.audit(valid)).latest.command.operationID
                let root = receipts.firstIndex { $0.operationID == latest }!
                var result = try #require(try JSONSerialization.jsonObject(with: receipts[root].resultData) as? [String: Any])
                var effects = result["effects"] as! [String: Any]; effects["retiredPoints"] = []
                result["effects"] = effects
                receipts[root] = .init(operationID: receipts[root].operationID, requestData: receipts[root].requestData,
                    resultData: try JSONSerialization.data(withJSONObject: result, options: .sortedKeys))
            } else { json["ordinal"] = 900 }
            if mode != "point" {
                let e = events[index]
                events[index] = .init(eventID: e.eventID, idempotencyKey: e.idempotencyKey, occurredAt: e.occurredAt,
                    kind: e.kind, payload: try JSONSerialization.data(withJSONObject: json, options: .sortedKeys))
            }
        }
        let actual = mode == "missingPositiveActual" ? valid.actualIntervals.filter { $0.endedAt == nil } : valid.actualIntervals
        let invalid = M3NativeReceiptAuthority.changing(valid, actual: actual, events: events, receipts: receipts)
        #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(invalid) }
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(invalid) }
        if case .blocked = M3NativeRecoveryReader.advice(for: invalid, at: f.clock.read()) {} else { Issue.record("Corrupt journal admitted by readiness") }
        let context = try f.context(valid)
        #expect(throws: (any Error).self) {
            _ = try M3NativeDayBoundarySource.observe(snapshot: invalid, reading: f.clock.read(), storeURL: f.repository.storeURL, context: context)
        }
        #expect(try f.repository.loadSnapshot() == valid)
        try f.record(invalid, name: "corrupt-\(mode)")
    }

    @Test("Generic mutation, reset, reminder, plan, compatibility and managed maintenance refuse unchanged")
    func unsupportedWriters() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        let p = try f.owner.beginOrRecover(), s = p.snapshot, bytes = try f.bytes()
        let r = try #require(s.runtime)
        let mutations: [() throws -> Void] = [
            { try f.repository.install(s) },
            { try f.repository.replaceRuntime(r) },
            { try f.repository.updateConfiguration(r.configuration, validating: { _,_ in }) },
            { try f.repository.mutateWorkdayConfiguration { r,_,_,_ in r.configuration } },
            { try f.repository.updateOnboarding(nil) },
            { try f.repository.replaceReminderDocument(.init(dateKey: f.first.storageKey, payload: Data("[]".utf8))) },
            { try f.repository.updateReminderDocument(dateKey: f.first.storageKey) { _ in Data("[]".utf8) } },
            { _ = try f.repository.replaceSessionForReset(Data("{}".utf8), actualIntervals: []) },
            { try f.repository.savePlanProposal(Data("{}".utf8), id: UUID()) },
            { _ = try f.repository.validateManagedRootProtocol(detaching: false) },
            { let plans = f.planService(); _ = try plans.save(blocks: [], for: f.first, expectedRevision: 1, within: plans.workday(for: f.first)) }
        ]
        for mutation in mutations {
            #expect(throws: (any Error).self) { try mutation() }
            #expect(try f.repository.loadSnapshot() == s && f.bytes() == bytes)
        }
        try f.reopen()
        #expect(try f.repository.loadSnapshot() == s && f.bytes() == bytes)
        try f.recordPreservation(s, bytes: bytes, name: "generic-writer-refusals")
    }

    @Test("Source requires genuine proof and Producer checkpoints without adding scheduler")
    func sourceProducer() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        let initial = try f.owner.beginOrRecover()
        let context = try f.context(initial.snapshot)
        let without = try M3NativeDayBoundarySource.observe(snapshot: initial.snapshot, reading: f.clock.read(), storeURL: f.repository.storeURL, context: context)
        #expect(without.deferral == .recoveryRequired)
        let withProof = try M3NativeDayBoundarySource.observe(snapshot: initial.snapshot, reading: f.clock.read(), storeURL: f.repository.storeURL, context: context, runningProof: initial.proof)
        #expect(withProof.deferral == nil && !withProof.shouldAdvance)
        let scheduler = NativeSessionScheduler()
        let unowned = M3NativeDayBoundaryProducer(repository: f.repository, clock: { f.clock.read() }, scheduler: scheduler)
        unowned.reconcile(context: context)
        #expect(unowned.publication.state == .deferred(.recoveryRequired))
        let producer = M3NativeDayBoundaryProducer(repository: f.repository, clock: { f.clock.read() }, scheduler: scheduler, nativeSessionOwner: f.owner)
        f.clock.now = f.midnight
        producer.reconcile(context: context)
        #expect(producer.publication.state == .ready)
        #expect(producer.lastNativeReceipt != nil)
        #expect(producer.publication.nextDeadline == nil && scheduler.count == 0)
        #expect(try #require(try M3NativeReceiptAuthority.audit(f.repository.loadSnapshot())).latest.checkpoint.at == f.clock.now)
    }

    @Test("Named calendar keeps predecessor, legal 1440 and DST duration", arguments: [SelectedDayPlanDate(year: 2027, month: 3, day: 14), .init(year: 2027, month: 11, day: 7)])
    func dst(first: SelectedDayPlanDate) throws {
        let f = try NativeSessionFixture(first: first, startMinute: 0, plan: false, zone: TimeZone(identifier: "America/New_York")!)
        defer { f.close() }
        let p = try f.owner.beginOrRecover()
        let coverage = try #require(try M3NativeReceiptAuthority.audit(p.snapshot)).origin.coverage
        let current = try #require(coverage.days[1].workday)
        #expect(current.endsAt.timeIntervalSince(current.startsAt) == (first.month == 3 ? 23 : 25) * 3600)
        #expect(coverage.days.count == 3 && coverage.days[0].dateKey < first.storageKey)
        #expect(coverage.endsAt == f.end)
        try f.record(p.snapshot, name: first.month == 3 ? "dst23" : "dst25")
    }

    @Test("Retired execution identity stays reserved after its row disappears")
    func retiredIdentityReuse() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        let p = try f.owner.beginOrRecover(), retiredID = try #require(p.snapshot.runtime?.activeExecutionID)
        _ = try f.owner.cleanClose()
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        let binding = try f.admission.bindNativeSession(repository: f.repository)
        let c = try M3NativeSessionCommand(operationID: retiredID, operation: .beginOrRecover, binding: binding,
            reading: f.clock.read(), snapshot: before, audit: M3NativeReceiptAuthority.audit(before))
        #expect(throws: M3NativeSessionError.invalidJournal) { _ = try f.repository.applyNativeSession(c, binding: binding, currentReading: f.clock.read()) }
        #expect(try f.repository.loadSnapshot() == before && f.bytes() == bytes)
    }

    @Test("Ordinary Actual same-instant close refuses without retiring its opening")
    func ordinaryZeroClose() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        let p = try f.owner.beginOrRecover(), bytes = try f.bytes()
        #expect(throws: (any Error).self) { _ = try f.owner.transitionActual(.manualRest) }
        #expect(try f.repository.loadSnapshot() == p.snapshot && f.bytes() == bytes)
        #expect(try #require(try M3NativeReceiptAuthority.audit(p.snapshot)).retiredPoints.isEmpty)
    }

    @Test("Current publication revokes proof on clock scope discontinuity")
    func publicationClockGuard() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        let p = try f.owner.beginOrRecover(), proof = try #require(p.proof)
        f.clock.scope = UUID()
        #expect(throws: M3NativeSessionError.invalidAuthority) { _ = try f.owner.currentPublication() }
        #expect(try !proof.admits(snapshot: p.snapshot, storeURL: f.repository.storeURL))
    }

    @Test("Save notification cannot acknowledge an unsaved root receipt")
    func saveReentrancy() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        let before = try f.repository.loadSnapshot()
        let binding = try f.admission.bindNativeSession(repository: f.repository), reading = f.clock.read()
        let c = try M3NativeSessionCommand(operationID: UUID(), operation: .beginOrRecover, binding: binding,
            reading: reading, snapshot: before, audit: nil)
        let repo = f.repository, probe = NativeSessionReentryProbe()
        let observer = NotificationCenter.default.addObserver(forName: NSManagedObjectContext.willSaveObjectsNotification, object: nil, queue: nil) { _ in
            probe.check {
                _ = try repo.applyNativeSession(c, binding: binding, currentReading: reading)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let r = try repo.applyNativeSession(c, binding: binding, currentReading: reading)
        #expect(probe.calls == 1 && probe.refused == 1 && probe.acknowledged == 0)
        #expect(r.operationID == c.operationID)
        #expect(try #require(try M3NativeReceiptAuthority.audit(repo.loadSnapshot())).latest.checkpoint.at == reading.wallTime)
        try repo.validate()
    }

    @Test("Genuine binding is attachment-specific and two frozen CAS commands commit only once")
    func bindingCAS() throws {
        let f = try NativeSessionFixture(), unrelated = try NativeSessionFixture()
        defer { f.close(); unrelated.close() }
        #expect(throws: M3NativeSessionError.invalidAuthority) {
            _ = try M3NativeSessionOwner(admission: f.admission, repository: unrelated.repository)
        }
        let s = try f.repository.loadSnapshot(), reading = f.clock.read()
        let binding = try f.admission.bindNativeSession(repository: f.repository)
        let first = try M3NativeSessionCommand(operationID: UUID(), operation: .beginOrRecover, binding: binding, reading: reading, snapshot: s, audit: nil)
        let second = try M3NativeSessionCommand(operationID: UUID(), operation: .beginOrRecover, binding: binding, reading: reading, snapshot: s, audit: nil)
        _ = try f.repository.applyNativeSession(first, binding: binding, currentReading: reading)
        let committed = try f.repository.loadSnapshot(), bytes = try f.bytes()
        #expect(throws: M3NativeSessionError.invalidAuthority) {
            _ = try f.repository.applyNativeSession(second, binding: binding, currentReading: reading)
        }
        #expect(try f.repository.loadSnapshot() == committed && f.bytes() == bytes)
        try f.reopen()
        #expect(throws: (any Error).self) { try binding.require(f.repository) }
    }

    @Test("Bare typed writers and maintenance cannot replay through native checkpoint guards")
    func bareAndMaintenance() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        _ = try f.owner.beginOrRecover()
        f.clock.now = f.clock.now.addingTimeInterval(60)
        let p = try f.owner.transitionActual(.manualRest)
        let t = try M3NativeWire.decode(M3ActualTransition.self, #require(p.receipt?.effects.children.first).requestData)
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try f.repository.transitionActual(t) }
        let boundary = try #require(try M3DayBoundaryService.prepare(snapshot: before, reading: .init(wallTime: f.midnight,
            continuousTime: f.clock.read().continuousTime), globalPolicy: .automatic, topology: .asymmetric,
            retryDelay: .oneMinute, identities: .init(boundary: UUID(), closePending: UUID(), closeActual: UUID(), enter: UUID(), execution: UUID(), pending: UUID())))
        #expect(throws: M3NativeSessionError.unsupportedMutation) { _ = try f.repository.applyDayBoundary(command: boundary) }
        // A failing retention validation sentinel proves refusal precedes any
        // authority/copy registration callback. It cannot mint native ownership.
        let sentinel = try NativeSessionHistorySentinel(root: #require(f.scope.isolatedDataRoot))
        #expect(throws: M3NativeSessionError.unsupportedMutation) {
            _ = try f.repository.clearHistoryAtomically(ownership: sentinel, prepare: { _ in throw NativeSessionProbeError.unexpected }, complete: { _,_ in true })
        }
        #expect(throws: M3NativeSessionError.unsupportedMutation) {
            _ = try f.repository.withOwnedHistoryMaintenance(ownership: sentinel) { _,_ in true }
        }
        #expect(throws: M3NativeSessionError.unsupportedMutation) {
            _ = try CoreDataM3DataRepository.produceManagedRetiredCopy(ownership: sentinel, admission: f.rootAdmission,
                copyID: UUID(), snapshot: before, registerProducing: { _ in throw NativeSessionProbeError.unexpected })
        }
        #expect(throws: M3RetentionSupportedAuthority.Failure.unsupportedField("native-session-lineage")) {
            _ = try M3RetentionSupportedAuthority.inspect(before, cutoff: f.clock.now, phase: .beforeClear)
        }
        #expect(try f.repository.loadSnapshot() == before && f.bytes() == bytes)
    }

    @Test("Unsupported compatibility, overnight and fixed-offset genesis remains unchanged", arguments: ["compatibility", "overnight", "fixed", "proposal", "reminder"])
    func unsupportedGenesis(mode: String) throws {
        let f = try NativeSessionFixture(plan: false, enabled: false)
        defer { f.close() }
        let s = try f.repository.loadSnapshot(), r = try #require(s.runtime)
        if mode == "compatibility" {
            try f.repository.replaceRuntime(.init(deviceID: r.deviceID, configuration: r.configuration,
                session: Data("{}".utf8), onboarding: nil, activeExecutionID: nil))
        } else if mode == "proposal" { try f.repository.savePlanProposal(Data("{}".utf8), id: UUID()) }
        else if mode == "reminder" { try f.repository.replaceReminderDocument(.init(dateKey: f.first.storageKey, payload: Data("[]".utf8))) }
        else {
            let old = try JSONDecoder().decode(GentleLoopConfiguration.self, from: r.configuration)
            let rules = old.workdayRules.map { WorkdayRule(id: $0.id, revision: $0.revision, weekday: $0.weekday,
                enabled: true, localStartTime: .init(hour: 23, minute: 0), localEndTime: .init(hour: 1, minute: 0)) }
            let config = GentleLoopConfiguration(workdayRules: mode == "overnight" ? rules : old.workdayRules,
                routineCadence: old.routineCadence, scheduleRules: old.scheduleRules,
                workdayCalendar: .init(anchorTimeZoneIdentifier: mode == "fixed" ? "GMT+0800" : f.zone.identifier,
                    baselineRules: mode == "overnight" ? rules : old.workdayRules))
            try f.repository.replaceRuntime(.init(deviceID: r.deviceID, configuration: try JSONEncoder().encode(config),
                session: nil, onboarding: nil, activeExecutionID: nil))
        }
        let before = try f.repository.loadSnapshot(), bytes = try f.bytes()
        #expect(throws: (any Error).self) { _ = try f.owner.beginOrRecover() }
        #expect(try f.repository.loadSnapshot() == before && f.bytes() == bytes)
        #expect(!M3NativeWire.contains(before))
        try f.recordPreservation(before, bytes: bytes, name: "unsupported-genesis-\(mode)", command: f.owner.unacknowledgedCommand)
    }

    @Test("A corrupt real SQLite tail refuses reopen without repair or normalization")
    func corruptPersistentTail() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        _ = try f.owner.beginOrRecover()
        let url = f.repository.storeURL
        try f.repository.shutdown()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [url.path, "UPDATE ZM3ACTIONEVENT SET ZPAYLOAD=x'7b7d' WHERE ZKIND='m3.native-session.commit.v1';"]
        let log = f.scope.directory.appending(path: "native-corrupt-sqlite.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let handle = try FileHandle(forWritingTo: log); defer { try? handle.close() }
        process.standardOutput = handle; process.standardError = handle
        try process.run(); process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let bytes = try f.bytes()
        #expect(throws: (any Error).self) {
            _ = try M3DataBootstrap.open(dataRootURL: #require(f.scope.isolatedDataRoot), now: f.clock.now,
                fallbackTimeZone: f.zone, makeID: UUID.init, admission: f.rootAdmission)
        }
        #expect(try f.bytes() == bytes)
        print("NATIVE_CORRUPT_PRESERVED:\(url.path)")
    }

    @Test("Real same-store different processes naturally exit and recover", arguments: [false, true])
    func crossProcess(clean: Bool) throws {
        let scope = try M3ExecutorLaunchScope.makeOwnedTestScope()
        let bundle = try #require(Bundle(for: NativeSessionTestBundle.self).executableURL)
        func run(_ mode: String) throws -> NativeSessionProcessEvidence {
            let log = scope.directory.appending(path: "native-\(mode).log")
            let child = try OwnedRootProcess(executable: URL(fileURLWithPath: CommandLine.arguments[0]), arguments: [
                "--test-bundle-path", bundle.path, "--testing-library", "swift-testing", "--filter", "NativeSessionProcessEntry/run"
            ], environment: ["GL_NATIVE_SESSION_SCOPE": scope.directory.path, "GL_NATIVE_SESSION_MODE": mode], log: log)
            #expect(child.join())
            let output = try child.capturedOutput()
            let errors = try child.capturedErrors()
            #expect(child.status == 0, "\(String(decoding: output, as: UTF8.self)) \(String(decoding: errors, as: UTF8.self))")
            return try JSONDecoder().decode(NativeSessionProcessEvidence.self,
                from: Data(contentsOf: scope.directory.appending(path: "native-\(mode).json")))
        }
        let a = try run(clean ? "clean" : "begin")
        let b = try run("recover")
        #expect(a.process != b.process && a.sessionID != b.sessionID)
        #expect(a.root == b.root && a.lineageID == b.lineageID && a.storeInode == b.storeInode)
        #expect(b.classification == (clean ? "unavailable" : "unknown"))
        #expect(b.revision == a.revision + 1)
        #expect(b.latestAt > a.latestAt)
        print("NATIVE_PROCESS_EVIDENCE:\(scope.directory.path)")
    }
}

private final class NativeSessionSaveClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: ClockReading
    private var changeCount = 0
    private var readCount = 0
    private var afterNextRead: ClockReading?
    init(_ reading: ClockReading) { current = reading }
    var changes: Int { lock.withLock { changeCount } }
    var reads: Int { lock.withLock { readCount } }
    func read() -> ClockReading {
        lock.withLock {
            readCount += 1
            let sampled = current
            if let afterNextRead { current = afterNextRead; self.afterNextRead = nil }
            return sampled
        }
    }
    func restoreForRetry(_ reading: ClockReading, followedBy next: ClockReading) {
        lock.withLock { current = reading; afterNextRead = next }
    }
    func changeOnce(to reading: ClockReading) {
        lock.withLock {
            guard changeCount == 0 else { return }
            current = reading; changeCount += 1
        }
    }
}
private struct NativeSessionPublicationEvidence: Encodable {
    let mode: String
    let lostACK: Bool
    let captured: ClockReading
    let postSave: ClockReading
    let saveChanges: Int
    let clockReads: Int
    let receipt: M3NativeSessionReceipt
    let proofIssued: Bool
    let coverageExhausted: Bool
}

@MainActor final class NativeSessionClock {
    var now: Date
    var scope = UUID()
    var seconds: TimeInterval = 100
    /// Moves the clock on by `by` once this many more readings were taken.
    var jump: (afterReads: Int, by: TimeInterval)?
    init(_ now: Date) { self.now = now }
    func read() -> ClockReading {
        if let next = jump {
            if next.afterReads == 0 { now += next.by; seconds += next.by; jump = nil }
            else { jump = (next.afterReads - 1, next.by) }
        }
        return .init(wallTime: now, continuousTime: .init(scopeID: scope, seconds: seconds))
    }
}

@MainActor private final class NativeSessionScheduler: RuntimeWakeScheduling {
    final class Cancellation: RuntimeWakeCancellation { func cancel() {} }
    var count = 0
    func schedule(after: TimeInterval, action: @escaping @MainActor () async -> Void) -> any RuntimeWakeCancellation {
        count += 1; return Cancellation()
    }
}

@MainActor final class NativeSessionFixture {
    let scope: M3ExecutorLaunchScope
    let admission: M3ProductionExecutorAdmission
    let rootAdmission: StorageRootAdmission
    let first: SelectedDayPlanDate
    let second: SelectedDayPlanDate
    let zone: TimeZone
    let midnight: Date
    let end: Date
    let authoredAt: Date
    var repository: CoreDataM3DataRepository
    var owner: M3NativeSessionOwner
    var clock: NativeSessionClock
    init(first: SelectedDayPlanDate = .init(year: 2027, month: 2, day: 11), startMinute: Int = 1410,
         kind: SelectedDayPlanBlockKind = .focus, policy: SelectedDayPlanStartPolicy? = .automatic,
         plan: Bool = true, enabled: Bool = true, zone: TimeZone = TimeZone(identifier: "America/Vancouver")!,
         workdayStart: Int = 0, workdayEnd: Int = 1440) throws {
        self.zone = zone
        self.first = first; second = try WorkdayCalendar.day(after: first)
        let now = try SelectedDayPlanTime.instant(on: first, minute: startMinute, in: zone)
        midnight = try SelectedDayPlanTime.instant(on: first, minute: 1440, in: zone)
        end = try SelectedDayPlanTime.instant(on: second, minute: 1440, in: zone)
        authoredAt = now.addingTimeInterval(-3 * 86400)
        scope = try M3ExecutorLaunchScope.makeOwnedTestScope()
        guard case let .owner(a) = try M3ProductionExecutorAdmission.enter(scope: scope) else { throw M3ExecutorAdmissionError.unavailable }
        admission = a
        let root = try #require(scope.isolatedDataRoot)
        rootAdmission = try #require(try StorageRootAdmission.join(at: root, role: .application))
        repository = try M3DataBootstrap.open(dataRootURL: root, now: now, fallbackTimeZone: zone, makeID: UUID.init, admission: rootAdmission).repository
        try Self.seed(repository, first: first, zone: zone, authoredAt: authoredAt, kind: kind, policy: policy, plan: plan, enabled: enabled, workdayStart: workdayStart, workdayEnd: workdayEnd)
        owner = try M3NativeSessionOwner(admission: admission, repository: repository)
        clock = NativeSessionClock(now)
        attachClock()
    }
    static func seed(_ repo: CoreDataM3DataRepository, first: SelectedDayPlanDate, zone: TimeZone,
                     authoredAt: Date, kind: SelectedDayPlanBlockKind = .focus, policy: SelectedDayPlanStartPolicy? = .automatic,
                     plan: Bool = true, enabled: Bool = true, workdayStart: Int = 0, workdayEnd: Int = 1440) throws {
        let rules = Weekday.allCases.map { WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: false,
            localStartTime: .init(hour: 9, minute: 0), localEndTime: .init(hour: 17, minute: 0)) }
        let config = GentleLoopConfiguration(workdayRules: rules, routineCadence: .recommended, scheduleRules: [],
            workdayCalendar: .init(anchorTimeZoneIdentifier: zone.identifier, baselineRules: rules))
        let device = UUID()
        try repo.install(.init(plannedOccurrences: [], actualIntervals: [], runtime: .init(deviceID: device,
            configuration: try JSONEncoder().encode(config), session: nil, onboarding: nil, activeExecutionID: nil), quarantine: [],
            deviceIdentities: [.init(deviceID: device, createdAt: authoredAt)]))
        if enabled {
            let workdays = FutureWorkdayService(repository: repo, clock: { authoredAt }, timeZone: zone)
            for date in [first, try WorkdayCalendar.day(after: first)] {
                try workdays.save(.init(isEnabled: true, startMinute: workdayStart, endMinute: workdayEnd), replacing: workdays.load(for: date))
            }
        }
        guard plan && enabled else { return }
        let plans = service(repo, zone: zone, authoredAt: authoredAt)
        for day in [first, try WorkdayCalendar.day(after: first)] {
            _ = try plans.save(blocks: [.init(id: UUID(), kind: kind, startMinute: workdayStart, endMinute: workdayEnd,
                note: "native authored", startPolicyOverride: policy)], for: day, expectedRevision: 0, within: plans.workday(for: day))
        }
    }
    static func service(_ repo: CoreDataM3DataRepository, zone: TimeZone, authoredAt: Date) -> PlanCommandService {
        PlanCommandService(store: M3SelectedDayPlanStore(repository: repo, timeZone: zone, observationClock: { authoredAt }),
            workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(configurationStore: M3GentleLoopConfigurationStore(repository: repo)),
            editPolicy: .unstarted(now: { authoredAt }, timeZoneIdentifier: zone.identifier))
    }
    func planService() -> PlanCommandService { Self.service(repository, zone: zone, authoredAt: authoredAt) }
    func attachClock() { let clock = clock; owner.holdClockForTesting { clock.read() } }
    func reopen() throws {
        try repository.shutdown()
        repository = try M3DataBootstrap.open(dataRootURL: #require(scope.isolatedDataRoot), now: clock.now, fallbackTimeZone: zone,
            makeID: UUID.init, admission: rootAdmission).repository
        owner = try M3NativeSessionOwner(admission: admission, repository: repository)
        attachClock()
    }
    func close() { try? repository.shutdown(); try? rootAdmission.close() }
    func bytes() throws -> [String: String] {
        let root = try #require(scope.isolatedDataRoot)
        let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]))
        var values: [String: String] = [:]
        for case let url as URL in files {
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                values[String(url.path.dropFirst(root.path.count))] = M3NativeWire.digest(try Data(contentsOf: url))
            }
        }
        return values
    }
    func context(_ s: M3DataSnapshot) throws -> M3NativeDayBoundaryContext {
        let a = try #require(try M3NativeReceiptAuthority.audit(s))
        return .init(storeURL: repository.storeURL, deviceID: s.runtime!.deviceID, generation: a.origin.lineageID,
            mode: .normalRunning, policy: .authorizedAutomatic(UUID()), topology: .asymmetric, retryDelay: .oneMinute,
            coverage: try M3NativeDayBoundaryCoverage.persisted(a.origin, configuration: s.runtime!.configuration))
    }
    func recordPreservation(_ before: M3DataSnapshot, bytes: [String: String], name: String,
                            command: M3NativeSessionCommand? = nil) throws {
        struct Evidence: Encodable {
            let version = 1
            let name: String
            let beforeSnapshotDigest: String
            let afterSnapshotDigest: String
            let beforeFileDigests: [String: String]
            let afterFileDigests: [String: String]
            let commandID: UUID?
            let commandDigest: String?
            let snapshotEqual: Bool
            let bytesEqual: Bool
        }
        let after = try repository.loadSnapshot(), afterBytes = try self.bytes()
        guard before == after, bytes == afterBytes else { throw NativeSessionProbeError.unexpected }
        let folder = scope.directory.appending(path: "native-preservation-\(name)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let beforeData = try M3NativeWire.encode(before), afterData = try M3NativeWire.encode(after)
        try beforeData.write(to: folder.appending(path: "before-snapshot.json"))
        try afterData.write(to: folder.appending(path: "after-snapshot.json"))
        let root = try #require(scope.isolatedDataRoot)
        // The failed/rejected operation already returned. Under this test's
        // sole admitted writer, these exact bytes are equal to the captured
        // pre-operation digest map. Copy them outside the managed data root
        // before an exact rollback retry changes the authority.
        for (relative, digest) in bytes {
            let source = URL(fileURLWithPath: root.path + relative)
            let data = try Data(contentsOf: source)
            guard M3NativeWire.digest(data) == digest else { throw NativeSessionProbeError.unexpected }
            let dest = URL(fileURLWithPath: folder.appending(path: "unchanged-original-bytes").path + relative)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: dest)
        }
        if let command { try M3NativeWire.encode(command).write(to: folder.appending(path: "frozen-command.json")) }
        let evidence = Evidence(name: name, beforeSnapshotDigest: M3NativeWire.digest(beforeData),
            afterSnapshotDigest: M3NativeWire.digest(afterData), beforeFileDigests: bytes, afterFileDigests: afterBytes,
            commandID: command?.operationID, commandDigest: try command.map { try M3NativeWire.digest($0) },
            snapshotEqual: before == after, bytesEqual: bytes == afterBytes)
        let path = folder.appending(path: "comparison.json")
        try M3NativeWire.encode(evidence).write(to: path)
        print("NATIVE_PRESERVATION_EVIDENCE:\(path.path)")
    }

    func record(_ s: M3DataSnapshot, name: String) throws {
        let path = scope.directory.appending(path: "native-\(name)-snapshot.json")
        try M3NativeWire.encode(s).write(to: path)
        print("NATIVE_SNAPSHOT_EVIDENCE:\(path.path)")
    }
}

private enum NativeSessionProbeError: Error { case unexpected }
private struct NativeSessionHistorySentinel: M3HistoryOwnership {
    let root: URL
    let managedRootID: UUID? = nil
    let managedEpoch: Int? = nil
    let manifestVersion = 4
    func validate() throws { throw NativeSessionProbeError.unexpected }
}
private final class NativeSessionReentryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var state = (calls: 0, refused: 0, acknowledged: 0)
    var calls: Int { lock.withLock { state.calls } }
    var refused: Int { lock.withLock { state.refused } }
    var acknowledged: Int { lock.withLock { state.acknowledged } }
    func check(_ body: () throws -> Void) {
        guard lock.withLock({ state.calls == 0 }) else { return }
        lock.withLock { state.calls += 1 }
        do { try body(); lock.withLock { state.acknowledged += 1 } }
        catch M3NativeSessionError.unsupportedMutation { lock.withLock { state.refused += 1 } }
        catch { Issue.record("Unexpected reentry failure: \(error)") }
    }
}

private final class NativeSessionTestBundle: NSObject {}
private struct NativeSessionProcessEvidence: Codable {
    let process: String; let sessionID: UUID; let root: M3NativeRootIdentity; let lineageID: UUID
    let storeInode: UInt64; let classification: String?; let revision: Int; let latestAt: Date
}

@Suite("Native session natural-exit helper")
struct NativeSessionProcessEntry {
    @Test @MainActor func run() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["GL_NATIVE_SESSION_SCOPE"], let mode = env["GL_NATIVE_SESSION_MODE"] else { return }
        let scope = try M3ExecutorLaunchScope.resolve(arguments: ["--gl-launch-check-scope", path])
        guard case let .owner(admission) = try M3ProductionExecutorAdmission.enter(scope: scope) else { throw M3ExecutorAdmissionError.unavailable }
        let root = try #require(scope.isolatedDataRoot)
        let date = SelectedDayPlanDate(year: 2027, month: 2, day: 11), zone = TimeZone(identifier: "America/Vancouver")!
        let start = try SelectedDayPlanTime.instant(on: date, minute: 600, in: zone)
        let now = start.addingTimeInterval(mode == "recover" ? 120 : 0)
        let rootOwner = try #require(try StorageRootAdmission.join(at: root, role: .application))
        let repo = try M3DataBootstrap.open(dataRootURL: root, now: now, fallbackTimeZone: zone, makeID: UUID.init, admission: rootOwner).repository
        defer { try? repo.shutdown(); try? rootOwner.close() }
        if mode != "recover" { try NativeSessionFixture.seed(repo, first: date, zone: zone, authoredAt: start.addingTimeInterval(-3 * 86400)) }
        else {
            if case .recoveryRequired = M3NativeRecoveryReader(repository: repo).observe(at: NativeSessionClock(now).read()) {} else {
                Issue.record("Reopened managed lineage did not require recovery")
            }
        }
        let owner = try M3NativeSessionOwner(admission: admission, repository: repo), clock = NativeSessionClock(now)
        owner.holdClockForTesting { clock.read() }
        var p = try owner.beginOrRecover()
        if mode == "clean" { clock.now = start.addingTimeInterval(60); p = try owner.cleanClose() }
        let s = p.snapshot, a = try #require(try M3NativeReceiptAuthority.audit(s))
        try repo.validate()
        let attrs = try FileManager.default.attributesOfItem(atPath: repo.storeURL.path)
        let evidence = NativeSessionProcessEvidence(process: a.latest.command.process, sessionID: a.latest.marker.sessionID,
            root: a.origin.root, lineageID: a.origin.lineageID, storeInode: (attrs[.systemFileNumber] as! NSNumber).uint64Value,
            classification: s.actualIntervals.first { [.unknown, .unavailable].contains($0.kind) }?.kind.rawValue,
            revision: s.runtime!.sessionRevision, latestAt: a.latest.checkpoint.at)
        try M3NativeWire.encode(evidence).write(to: scope.directory.appending(path: "native-\(mode).json"))
        try M3NativeWire.encode(s).write(to: scope.directory.appending(path: "native-\(mode)-snapshot.json"))
        print("NATIVE_HELPER_NATURAL_EXIT:\(mode):\(a.latest.command.process)")
    }
}
#endif
