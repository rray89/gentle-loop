#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

/// R2-F2-N4: a real second process relaunches a global lineage on day 2,
/// after its first tracked Workday ended. Option A: the relaunch baseline is
/// recorded, but no Actual, Pending, claim, proof or wake appears on day 2.
/// Run with GL_GLOBAL_POLICY_DAY2_PHASE=create, then =recover, in two
/// separate `swift test` processes sharing GL_GLOBAL_POLICY_EVIDENCE.
@Suite("Global policy day-2 relaunch after tracking end", .serialized) @MainActor
struct M3NativeGlobalPolicyDay2ProcessTests {
    static let variants = ["ask", "auto"]

    @Test(.enabled(if: ProcessInfo.processInfo.environment["GL_GLOBAL_POLICY_DAY2_PHASE"] != nil))
    func day2Relaunch() throws {
        let evidence = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["GL_GLOBAL_POLICY_EVIDENCE"]), isDirectory: true)
        let phase = try #require(ProcessInfo.processInfo.environment["GL_GLOBAL_POLICY_DAY2_PHASE"])
        for variant in Self.variants {
            let pointer = evidence.appending(path: "day2-scope-\(variant).txt")
            if phase == "create" {
                let x = try M3NativeGlobalPolicyTests.Rig(); defer { x.close() }
                try x.policy(variant == "ask" ? .askFirst : .automatic)
                for minute in [610, 640, 660, 1020] { try x.at(minute); x.producer.reconcile() }
                #expect(x.producer.state == .needsCoverage && x.producer.nextWake == nil)
                #expect(try x.snapshot().runtime?.activeExecutionID == nil)
                try x.f.record(try x.snapshot(), name: "global-day2-create-\(variant)")
                try Data(x.f.scope.directory.path.utf8).write(to: pointer)
                // The process ends without a clean close: tracking end leaves no
                // proof for one, so the relaunch recovers an unclean exit.
                print("GLOBAL_DAY2_CREATE:\(variant):\(x.f.scope.directory.path):\(getpid())")
                continue
            }
            #expect(phase == "recover")
            let directory = URL(fileURLWithPath: String(decoding: try Data(contentsOf: pointer), as: UTF8.self), isDirectory: true)
            let scope = try M3ExecutorLaunchScope.resolve(arguments: ["--gl-launch-check-scope", directory.path])
            guard case let .owner(admission) = try M3ProductionExecutorAdmission.enter(scope: scope) else { throw M3ExecutorAdmissionError.unavailable }
            let zone = try #require(TimeZone(identifier: "America/Vancouver"))
            let first = SelectedDayPlanDate(year: 2027, month: 2, day: 11), second = SelectedDayPlanDate(year: 2027, month: 2, day: 12)
            let clock = NativeSessionClock(try SelectedDayPlanTime.instant(on: second, minute: 570, in: zone))
            let dataRoot = try #require(scope.isolatedDataRoot)
            let rootAdmission = try #require(try StorageRootAdmission.join(at: dataRoot, role: .application))
            let repository = try M3DataBootstrap.open(dataRootURL: dataRoot, now: clock.now,
                fallbackTimeZone: zone, makeID: UUID.init, admission: rootAdmission).repository
            defer { try? repository.shutdown(); try? rootAdmission.close() }
            let owner = try M3NativeSessionOwner(admission: admission, repository: repository); owner.holdClockForTesting { clock.read() }
            let before = try repository.loadSnapshot(), beforeAudit = try #require(try M3NativeReceiptAuthority.audit(before))
            #expect(M3NativeRecoveryReader.advice(for: before, at: clock.read()) == .recoveryRequired)
            let life = try owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
            let recovery = try owner.receiveLifecycle()
            // Recorded, not refused: a new session and lifecycle registration, no proof.
            #expect(recovery.proof == nil, "\(variant): relaunch proof after tracking end")
            #expect(life.queuedFactsForTesting.isEmpty)
            let deliveries = GlobalPolicyDeliveries(), scheduler = GlobalPolicyScheduler()
            let producer = try M3NativeAskProducer.makeGlobalForTesting(repository: repository, owner: owner,
                clock: { clock.read() }, scheduler: scheduler, recorder: { deliveries.claims.append($0); return .init(claimID: $0.claimID, notification: .denied, companion: .recorded) })
            defer { producer.stop() }; try owner.prepareExecutionPolicyForTesting(); producer.reconcile()
            let later = try SelectedDayPlanTime.instant(on: second, minute: 615, in: zone)
            clock.seconds += later.timeIntervalSince(clock.now); clock.now = later; producer.reconcile()
            let snapshot = try repository.loadSnapshot(), audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
            try repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
            _ = try M3NativeTemporalFrontier.current(snapshot, prior: audit.latest, at: clock.now, context: audit.context)
            _ = try M3NativeTemporalFrontier.boundary(snapshot, prior: audit.latest, context: audit.context)
            let dayEnd = try SelectedDayPlanTime.instant(on: first, minute: 1020, in: zone)
            #expect(audit.latest.marker.sessionID != beforeAudit.latest.marker.sessionID, "\(variant): relaunch not recorded")
            #expect(audit.latest.lifecycleState?.mode == .interactive)
            #expect(audit.origin.root == beforeAudit.origin.root && audit.context.globalPolicy == beforeAudit.context.globalPolicy)
            #expect(snapshot.actionReceipts.filter { before.actionReceipts.map(\.operationID).contains($0.operationID) } == before.actionReceipts)
            #expect(snapshot.runtime?.activeExecutionID == nil && M3NativeAskEpisode.current(snapshot) == nil,
                "\(variant): open Actual \(String(describing: M3NativeAskEpisode.current(snapshot)))")
            #expect(snapshot.actualIntervals.allSatisfy { $0.startedAt < dayEnd && ($0.endedAt.map { $0 <= dayEnd } ?? false) },
                "\(variant): Actual beyond day-1 tracking end \(snapshot.actualIntervals.filter { $0.startedAt >= dayEnd })")
            #expect(try M3NativeAskEpisode.pending(snapshot)?.status != .awaitingDecision)
            #expect(try M3NativeAskEpisode.claims(snapshot).count == M3NativeAskEpisode.claims(before).count && deliveries.claims.isEmpty)
            #expect(producer.state == .needsCoverage && producer.nextWake == nil && scheduler.activeCount == 0,
                "\(variant): producer \(producer.state)")
            #expect(owner.unacknowledgedCommand == nil)
            try M3NativeWire.encode(snapshot).write(to: directory.appending(path: "native-global-day2-recover-snapshot.json"))
            print("GLOBAL_DAY2_RECOVER:\(variant):\(directory.path):\(getpid()):state=\(producer.state)")
        }
    }

    /// R2-F2-F1 (review R1): the process crashes on day 1 at 11:00 with an
    /// Actual still open, so no closure ever recorded the day-1 end. A real
    /// second process relaunches on day 2 at 09:30. The structural end still
    /// ends the lineage: day 1 is closed and gapped, day 2 never opens.
    /// Run with GL_GLOBAL_POLICY_R1_PHASE=create, then =recover.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["GL_GLOBAL_POLICY_R1_PHASE"] != nil))
    func crashBeforeEndRelaunch() throws {
        let evidence = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["GL_GLOBAL_POLICY_EVIDENCE"]), isDirectory: true)
        let phase = try #require(ProcessInfo.processInfo.environment["GL_GLOBAL_POLICY_R1_PHASE"])
        for variant in ["ask", "auto", "protected-ask", "protected-auto"] {
            let pointer = evidence.appending(path: "r1-scope-\(variant).txt"), protected = variant.hasPrefix("protected")
            if phase == "create" {
                let x = try M3NativeGlobalPolicyTests.Rig(protected: protected, bundle: "com.example.other"); defer { x.close() }
                try x.policy(variant.hasSuffix("ask") ? .askFirst : .automatic)
                for minute in [610, 640, 660] { try x.at(minute); x.producer.reconcile() }
                let open = M3NativeAskEpisode.current(try x.snapshot())
                #expect(open != nil, "\(variant): fixture must crash with an Actual open")
                try x.f.record(try x.snapshot(), name: "global-r1-create-\(variant)")
                try Data(x.f.scope.directory.path.utf8).write(to: pointer)
                print("GLOBAL_R1_CREATE:\(variant):\(x.f.scope.directory.path):\(getpid()):open=\(open.map { "\($0.kind)" } ?? "nil")")
                continue
            }
            #expect(phase == "recover")
            let directory = URL(fileURLWithPath: String(decoding: try Data(contentsOf: pointer), as: UTF8.self), isDirectory: true)
            let scope = try M3ExecutorLaunchScope.resolve(arguments: ["--gl-launch-check-scope", directory.path])
            guard case let .owner(admission) = try M3ProductionExecutorAdmission.enter(scope: scope) else { throw M3ExecutorAdmissionError.unavailable }
            let zone = try #require(TimeZone(identifier: "America/Vancouver"))
            let first = SelectedDayPlanDate(year: 2027, month: 2, day: 11), second = SelectedDayPlanDate(year: 2027, month: 2, day: 12)
            let clock = NativeSessionClock(try SelectedDayPlanTime.instant(on: second, minute: 570, in: zone))
            let dataRoot = try #require(scope.isolatedDataRoot)
            let rootAdmission = try #require(try StorageRootAdmission.join(at: dataRoot, role: .application))
            let repository = try M3DataBootstrap.open(dataRootURL: dataRoot, now: clock.now,
                fallbackTimeZone: zone, makeID: UUID.init, admission: rootAdmission).repository
            defer { try? repository.shutdown(); try? rootAdmission.close() }
            let owner = try M3NativeSessionOwner(admission: admission, repository: repository); owner.holdClockForTesting { clock.read() }
            let before = try repository.loadSnapshot(), beforeAudit = try #require(try M3NativeReceiptAuthority.audit(before))
            let dayEnd = try SelectedDayPlanTime.instant(on: first, minute: 1020, in: zone)
            #expect(beforeAudit.context.globalTrackingEnd == dayEnd, "\(variant): end not fixed at adoption")
            let life = try owner.makeLifecycleSourceForTesting(interactivity: .confirmed)
            let recovery = try owner.receiveLifecycle()
            #expect(recovery.proof == nil, "\(variant): relaunch proof after tracking end")
            #expect(life.queuedFactsForTesting.isEmpty)
            if protected { _ = try owner.makeFrontmostSourceForTesting(bundleIdentifier: "com.example.other") }
            let deliveries = GlobalPolicyDeliveries(), scheduler = GlobalPolicyScheduler()
            let producer = try M3NativeAskProducer.makeGlobalForTesting(repository: repository, owner: owner,
                clock: { clock.read() }, scheduler: scheduler, recorder: { deliveries.claims.append($0); return .init(claimID: $0.claimID, notification: .denied, companion: .recorded) })
            defer { producer.stop() }; try owner.prepareExecutionPolicyForTesting(); producer.reconcile()
            let later = try SelectedDayPlanTime.instant(on: second, minute: 615, in: zone)
            clock.seconds += later.timeIntervalSince(clock.now); clock.now = later; producer.reconcile()
            let snapshot = try repository.loadSnapshot(), audit = try #require(try M3NativeReceiptAuthority.audit(snapshot))
            try repository.validate(); try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
            _ = try M3NativeTemporalFrontier.current(snapshot, prior: audit.latest, at: clock.now, context: audit.context)
            _ = try M3NativeTemporalFrontier.boundary(snapshot, prior: audit.latest, context: audit.context)
            #expect(audit.latest.marker.sessionID != beforeAudit.latest.marker.sessionID, "\(variant): relaunch not recorded")
            #expect(audit.context.globalTrackingEnd == dayEnd && audit.context.globalPolicy == beforeAudit.context.globalPolicy)
            #expect(snapshot.actionReceipts.filter { before.actionReceipts.map(\.operationID).contains($0.operationID) } == before.actionReceipts)
            #expect(snapshot.runtime?.activeExecutionID == nil && M3NativeAskEpisode.current(snapshot) == nil,
                "\(variant): open Actual \(String(describing: M3NativeAskEpisode.current(snapshot)))")
            #expect(snapshot.actualIntervals.allSatisfy { $0.startedAt < dayEnd && ($0.endedAt.map { $0 <= dayEnd } ?? false) },
                "\(variant): Actual beyond day-1 tracking end \(snapshot.actualIntervals.filter { $0.startedAt >= dayEnd || $0.endedAt.map { $0 > dayEnd } ?? true })")
            // The crash gap on day 1 is still recorded up to the tracking end.
            #expect(snapshot.actualIntervals.contains { $0.endedAt == dayEnd }, "\(variant): day-1 gap not closed at its end")
            #expect(try M3NativeAskEpisode.pending(snapshot)?.status != .awaitingDecision)
            #expect(try M3NativeAskEpisode.claims(snapshot).count == M3NativeAskEpisode.claims(before).count && deliveries.claims.isEmpty)
            #expect(producer.state == .needsCoverage && producer.nextWake == nil && scheduler.activeCount == 0,
                "\(variant): producer \(producer.state)")
            #expect(owner.unacknowledgedCommand == nil)
            try M3NativeWire.encode(snapshot).write(to: directory.appending(path: "native-global-r1-recover-snapshot.json"))
            print("GLOBAL_R1_RECOVER:\(variant):\(directory.path):\(getpid()):state=\(producer.state)")
        }
    }
}
#endif
