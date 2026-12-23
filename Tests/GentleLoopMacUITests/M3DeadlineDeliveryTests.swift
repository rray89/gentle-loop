import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M3 deadline source")
struct M3DeadlineSourceTests {
    @Test("Full gap, compressed short gap, first block, and back-to-back boundaries")
    func headsUpCompression() {
        let full = DeadlineFixture.observation(.fullGap)
        #expect(M3DeadlineSource.nextDeadline(in: full, after: DeadlineFixture.anchor)?.deliveryAt
            == DeadlineFixture.anchor.addingTimeInterval(300))

        let short = DeadlineFixture.observation(.shortGap)
        #expect(M3DeadlineSource.nextDeadline(in: short, after: DeadlineFixture.anchor)?.deliveryAt
            == DeadlineFixture.anchor.addingTimeInterval(540))

        let first = DeadlineFixture.observation(.firstBlock)
        #expect(M3DeadlineSource.nextDeadline(in: first, after: DeadlineFixture.anchor)?.deliveryAt
            == DeadlineFixture.anchor.addingTimeInterval(300))

        let adjacent = DeadlineFixture.observation(.backToBack)
        #expect(M3DeadlineSource.nextDeadline(in: adjacent, after: DeadlineFixture.anchor) == nil)
    }

    @Test("First-block heads-up is omitted when it falls before Workday coverage")
    func firstBlockOutsideCoverage() {
        let observation = DeadlineFixture.observation(
            .firstBlock,
            workdayStartsAt: DeadlineFixture.anchor.addingTimeInterval(8 * 60)
        )
        #expect(M3DeadlineSource.nextDeadline(in: observation, after: DeadlineFixture.anchor) == nil)
    }

    @Test("Overlapping or inconsistent native plan values fail closed")
    func invalidScheduleFailsClosed() {
        let overlapping = DeadlineFixture.observation(.overlap)
        #expect(M3DeadlineSource.nextDeadline(in: overlapping, after: DeadlineFixture.anchor) == nil)

        let inconsistent = DeadlineFixture.observation(.inconsistent)
        #expect(M3DeadlineSource.nextDeadline(in: inconsistent, after: DeadlineFixture.anchor) == nil)

        let valid = DeadlineFixture.observation(.fullGap)
        let ambiguousCoverage = M3DeadlineScheduleObservation(
            planRevision: valid.planRevision,
            occurrences: valid.occurrences,
            workdays: valid.workdays + valid.workdays,
            currentState: valid.currentState,
            availability: valid.availability,
            applicationState: valid.applicationState,
            generation: valid.generation
        )
        #expect(M3DeadlineSource.nextDeadline(in: ambiguousCoverage, after: DeadlineFixture.anchor) == nil)
    }

    @Test("Only the earliest valid future deadline is selected")
    func onlyEarliestDeadline() {
        let observation = DeadlineFixture.observation(.threeBlocks)
        let first = M3DeadlineSource.nextDeadline(in: observation, after: DeadlineFixture.anchor)
        guard let first else {
            Issue.record("Expected the second native occurrence to have the earliest future deadline.")
            return
        }
        #expect(first.occurrence.occurrenceID == observation.occurrences[1].occurrenceID)
        #expect(first.deliveryAt == DeadlineFixture.anchor.addingTimeInterval(300))

        let second = M3DeadlineSource.nextDeadline(
            in: observation,
            after: DeadlineFixture.anchor.addingTimeInterval(300),
            excluding: [first.identity.deduplicationKey]
        )
        #expect(second?.occurrence.occurrenceID == observation.occurrences[2].occurrenceID)
        #expect(second?.deliveryAt == DeadlineFixture.anchor.addingTimeInterval(900))
    }

    @Test("Notification permission decisions preserve the operating-system status")
    func notificationPermissionMatrix() {
        #expect(M3HeadsUpNotificationPermissionDecision.decision(for: .authorized) == .deliver)
        #expect(M3HeadsUpNotificationPermissionDecision.decision(for: .provisional) == .deliver)
        #expect(M3HeadsUpNotificationPermissionDecision.decision(for: .ephemeral) == .deliver)
        #expect(M3HeadsUpNotificationPermissionDecision.decision(for: .denied) == .denied)
        #expect(M3HeadsUpNotificationPermissionDecision.decision(for: .notDetermined) == .permissionNotRequested)
        #expect(M3HeadsUpNotificationPermissionDecision.decision(for: .unknown) == .unavailable)
    }
}

@Suite("M3 deadline delivery")
struct M3DeadlineDeliveryTests {
    @Test("Background app remains distinct from Away and unknown session evidence")
    @MainActor
    func availabilityRouting() {
        for (availability, applicationState) in [
            (M3DeadlineSessionAvailability.activeUnlocked, M3DeadlineApplicationState.foreground),
            (.activeUnlocked, .background),
            (.away, .foreground),
            (.unknown, .foreground),
        ] {
            let clock = DeadlineTestClock(now: DeadlineFixture.anchor)
            let timer = RecordingM3DeadlineScheduler()
            let notification = RecordingM3HeadsUpNotificationDelivery(result: .accepted)
            let companion = RecordingM3HeadsUpCompanionPresenter()
            let coordinator = M3DeadlineCoordinator(
                clock: { clock.now },
                scheduler: timer,
                notificationDelivery: notification,
                companionPresenter: companion
            )
            coordinator.update(
                DeadlineFixture.observation(
                    .fullGap,
                    availability: availability,
                    applicationState: applicationState,
                    currentState: availability == .unknown ? .unknown : .idle
                ),
                at: clock.now
            )
            clock.now = DeadlineFixture.anchor.addingTimeInterval(300)
            #expect(timer.fireIfDue(at: clock.now))
            #expect(notification.deliveries.count == 1)
            #expect(companion.presentations.count == (availability == .activeUnlocked ? 1 : 0))
        }
    }

    @Test("Unavailable sessions and unavailable actual state schedule no reminder")
    @MainActor
    func unavailableSuppressesDeadline() {
        for observation in [
            DeadlineFixture.observation(.fullGap, availability: .unavailable, currentState: .unavailable),
            DeadlineFixture.observation(.fullGap, currentState: .unavailable),
        ] {
            let timer = RecordingM3DeadlineScheduler()
            let coordinator = M3DeadlineCoordinator(
                clock: { DeadlineFixture.anchor },
                scheduler: timer,
                notificationDelivery: RecordingM3HeadsUpNotificationDelivery(result: .accepted),
                companionPresenter: RecordingM3HeadsUpCompanionPresenter()
            )
            coordinator.update(observation, at: DeadlineFixture.anchor)
            #expect(coordinator.nextDeadline == nil)
            #expect(timer.activeDeadline == nil)
        }
    }

    @Test("Delivery outcomes are reported without retry or execution-state mutation")
    @MainActor
    func boundedDeliveryAndSnapshotInvariance() throws {
        let observation = DeadlineFixture.observation(.fullGap)
        let snapshot = M3DataSnapshot(
            plannedOccurrences: observation.occurrences,
            actualIntervals: [M3ActualInterval(
                executionID: UUID(uuidString: "A0700000-0000-0000-0000-000000000900")!,
                kind: .focus,
                startedAt: DeadlineFixture.anchor,
                endedAt: nil,
                plannedOccurrenceID: observation.occurrences[0].occurrenceID,
                reasonCode: "m3.deadline.test"
            )],
            runtime: nil,
            quarantine: []
        )
        let before = try DeadlineFixture.snapshotBytes(snapshot)

        for expected in [
            M3HeadsUpNotificationResult.accepted,
            .denied,
            .permissionNotRequested,
            .failed("temporary delivery error"),
        ] {
            let clock = DeadlineTestClock(now: DeadlineFixture.anchor)
            let timer = RecordingM3DeadlineScheduler()
            let notification = RecordingM3HeadsUpNotificationDelivery(result: expected)
            let companion = RecordingM3HeadsUpCompanionPresenter()
            let coordinator = M3DeadlineCoordinator(
                clock: { clock.now },
                scheduler: timer,
                notificationDelivery: notification,
                companionPresenter: companion
            )
            coordinator.update(observation, at: clock.now)
            clock.now = DeadlineFixture.anchor.addingTimeInterval(300)
            #expect(timer.fireIfDue(at: clock.now))
            #expect(coordinator.notificationResult == expected)
            #expect(coordinator.deliveryAttemptCount == 1)
            #expect(companion.presentations.count == 1)

            coordinator.clockDidChange(to: DeadlineFixture.anchor)
            #expect(timer.activeDeadline == nil)
            #expect(notification.deliveries.count == 1)
            #expect(try DeadlineFixture.snapshotBytes(snapshot) == before)
        }
    }

    @Test("Forward clock jumps skip expired heads-ups and backward jumps do not replay them")
    @MainActor
    func clockJumpsDoNotReplay() {
        let observation = DeadlineFixture.observation(.fullGap)
        let forwardClock = DeadlineTestClock(now: DeadlineFixture.anchor)
        let forwardTimer = RecordingM3DeadlineScheduler()
        let forwardDelivery = RecordingM3HeadsUpNotificationDelivery(result: .accepted)
        let forward = M3DeadlineCoordinator(
            clock: { forwardClock.now },
            scheduler: forwardTimer,
            notificationDelivery: forwardDelivery,
            companionPresenter: RecordingM3HeadsUpCompanionPresenter()
        )
        forward.update(observation, at: forwardClock.now)
        forwardClock.now = DeadlineFixture.anchor.addingTimeInterval(301)
        forward.clockDidChange(to: forwardClock.now)
        #expect(forwardDelivery.deliveries.isEmpty)
        #expect(forward.nextDeadline == nil)

        let backwardClock = DeadlineTestClock(now: DeadlineFixture.anchor)
        let backwardTimer = RecordingM3DeadlineScheduler()
        let backwardDelivery = RecordingM3HeadsUpNotificationDelivery(result: .accepted)
        let backward = M3DeadlineCoordinator(
            clock: { backwardClock.now },
            scheduler: backwardTimer,
            notificationDelivery: backwardDelivery,
            companionPresenter: RecordingM3HeadsUpCompanionPresenter()
        )
        backward.update(observation, at: backwardClock.now)
        backwardClock.now = DeadlineFixture.anchor.addingTimeInterval(300)
        #expect(backwardTimer.fireIfDue(at: backwardClock.now))
        backwardClock.now = DeadlineFixture.anchor
        backward.clockDidChange(to: backwardClock.now)
        #expect(backwardDelivery.deliveries.count == 1)
        #expect(backward.deliveryAttemptCount == 1)
        #expect(backward.nextDeadline == nil)
    }

    @Test("Clock changes rearm pending timers and early callbacks cannot strand them")
    @MainActor
    func clockChangesRearmPendingDeadline() {
        let clock = DeadlineTestClock(now: DeadlineFixture.anchor)
        let timer = RecordingM3DeadlineScheduler()
        let notification = RecordingM3HeadsUpNotificationDelivery(result: .accepted)
        let coordinator = M3DeadlineCoordinator(
            clock: { clock.now },
            scheduler: timer,
            notificationDelivery: notification,
            companionPresenter: RecordingM3HeadsUpCompanionPresenter()
        )
        coordinator.update(DeadlineFixture.observation(.fullGap), at: clock.now)
        let originalToken = timer.activeToken!

        clock.now = DeadlineFixture.anchor.addingTimeInterval(-60)
        coordinator.clockDidChange(to: clock.now)
        let rearmedToken = timer.activeToken!
        #expect(rearmedToken != originalToken)
        timer.fireStale(token: originalToken)
        #expect(timer.activeToken == rearmedToken)
        #expect(notification.deliveries.isEmpty)

        // Simulate a one-shot callback from the rearmed timer arriving before
        // its absolute deadline after the wall clock moved backward.
        timer.fireStale(token: rearmedToken)
        let earlyCallbackReplacement = timer.activeToken!
        #expect(earlyCallbackReplacement != rearmedToken)
        #expect(notification.deliveries.isEmpty)

        // A forward jump past the deadline skips it without a catch-up send.
        clock.now = DeadlineFixture.anchor.addingTimeInterval(301)
        coordinator.clockDidChange(to: clock.now)
        #expect(timer.activeToken == nil)
        #expect(notification.deliveries.isEmpty)

        // Rolling back before the deadline makes it eligible again, with a
        // fresh relative timer. It may deliver once when actually due.
        clock.now = DeadlineFixture.anchor
        coordinator.clockDidChange(to: clock.now)
        let rollbackToken = timer.activeToken!
        #expect(rollbackToken != earlyCallbackReplacement)
        clock.now = DeadlineFixture.anchor.addingTimeInterval(300)
        #expect(timer.fireIfDue(at: clock.now))
        #expect(notification.deliveries.count == 1)
    }

    #if DEBUG
    // Debug only: the Temporal Lab panel model and its manual scheduler.
    @Test("Temporal Lab picker changes refresh the armed observation")
    @MainActor
    func temporalLabPickerChangesRefreshObservation() {
        let scheduler = TemporalLabManualDeadlineScheduler()
        let companion = RecordingM3HeadsUpCompanionPresenter()
        let model = TemporalLabDeadlinePanelModel(
            anchor: DeadlineFixture.anchor,
            scheduler: scheduler,
            companionPresenter: companion
        )
        model.arm()
        let originalToken = scheduler.activeToken!

        model.selectApplicationState(.background)
        let backgroundToken = scheduler.activeToken!
        #expect(backgroundToken != originalToken)
        scheduler.fireStale(token: originalToken)
        #expect(scheduler.activeToken == backgroundToken)
        #expect(model.coordinator.deliveryAttemptCount == 0)

        model.selectAvailability(.away)
        let awayToken = scheduler.activeToken!
        #expect(awayToken != backgroundToken)
        scheduler.fireStale(token: backgroundToken)
        #expect(scheduler.activeToken == awayToken)
        #expect(model.coordinator.deliveryAttemptCount == 0)

        // A schedule change while armed replaces the captured observation;
        // switching to an invalid schedule removes its pending timer.
        model.selectScenario(.firstBlock)
        let firstBlockToken = scheduler.activeToken!
        #expect(firstBlockToken != awayToken)
        scheduler.fireStale(token: awayToken)
        #expect(scheduler.activeToken == firstBlockToken)
        #expect(model.coordinator.deliveryAttemptCount == 0)

        model.selectScenario(.backToBack)
        #expect(model.coordinator.nextDeadline == nil)
        #expect(scheduler.activeToken == nil)
        scheduler.fireStale(token: firstBlockToken)
        #expect(model.coordinator.deliveryAttemptCount == 0)

        model.selectScenario(.fullGap)
        let fullGapToken = scheduler.activeToken!
        model.selectAvailability(.unavailable)
        #expect(model.coordinator.nextDeadline == nil)
        #expect(scheduler.activeToken == nil)
        scheduler.fireStale(token: fullGapToken)
        #expect(model.coordinator.deliveryAttemptCount == 0)
        #expect(companion.presentations.isEmpty)

        let awayScheduler = TemporalLabManualDeadlineScheduler()
        let awayCompanion = RecordingM3HeadsUpCompanionPresenter()
        let awayModel = TemporalLabDeadlinePanelModel(
            anchor: DeadlineFixture.anchor,
            scheduler: awayScheduler,
            companionPresenter: awayCompanion
        )
        awayModel.arm()
        let activeToken = awayScheduler.activeToken!
        awayModel.selectAvailability(.away)
        let updatedAwayToken = awayScheduler.activeToken!
        awayScheduler.fireStale(token: activeToken)
        #expect(awayScheduler.activeToken == updatedAwayToken)
        #expect(awayModel.coordinator.deliveryAttemptCount == 0)
        awayModel.clock.now = awayScheduler.scheduledAt!
        #expect(awayScheduler.fireIfDue(at: awayModel.clock.now))
        #expect(awayModel.coordinator.deliveryAttemptCount == 1)
        #expect(awayModel.coordinator.notificationResult == .denied)
        #expect(awayModel.coordinator.companionResult == .notPresented)
        #expect(awayCompanion.presentations.isEmpty)
    }
    #endif

    @Test("Delivered identity deduplication survives more than 128 deadlines and rollback")
    @MainActor
    func deliveredIdentityDedupeDoesNotEvictAfter128() {
        let clock = DeadlineTestClock(now: DeadlineFixture.anchor)
        let timer = RecordingM3DeadlineScheduler()
        let notification = RecordingM3HeadsUpNotificationDelivery(result: .accepted)
        let coordinator = M3DeadlineCoordinator(
            clock: { clock.now },
            scheduler: timer,
            notificationDelivery: notification,
            companionPresenter: RecordingM3HeadsUpCompanionPresenter()
        )

        for index in 0..<129 {
            clock.now = DeadlineFixture.anchor
            let observation = DeadlineFixture.singleOccurrence(
                identitySuffix: index,
                generation: UInt64(index + 1)
            )
            coordinator.update(observation, at: clock.now)
            clock.now = DeadlineFixture.anchor.addingTimeInterval(300)
            #expect(timer.fireIfDue(at: clock.now))
        }

        #expect(notification.deliveries.count == 129)
        #expect(coordinator.deliveryAttemptCount == 129)

        // The first identity remains excluded after many later deliveries and
        // a rollback, so the bounded session ledger cannot replay it.
        clock.now = DeadlineFixture.anchor
        coordinator.update(
            DeadlineFixture.singleOccurrence(identitySuffix: 0, generation: 130),
            at: clock.now
        )
        #expect(coordinator.nextDeadline == nil)
        #expect(timer.activeToken == nil)
        #expect(notification.deliveries.count == 129)
        #expect(coordinator.deliveryAttemptCount == 129)
    }

    @Test("One replaceable deadline remains outstanding as later blocks are planned")
    @MainActor
    func oneOutstandingTimer() {
        let clock = DeadlineTestClock(now: DeadlineFixture.anchor)
        let timer = RecordingM3DeadlineScheduler()
        let coordinator = M3DeadlineCoordinator(
            clock: { clock.now },
            scheduler: timer,
            notificationDelivery: RecordingM3HeadsUpNotificationDelivery(result: .accepted),
            companionPresenter: RecordingM3HeadsUpCompanionPresenter()
        )
        coordinator.update(DeadlineFixture.observation(.threeBlocks), at: clock.now)
        #expect(timer.activeEventCount == 1)
        #expect(timer.peakActiveEventCount == 1)

        clock.now = DeadlineFixture.anchor.addingTimeInterval(300)
        #expect(timer.fireIfDue(at: clock.now))
        #expect(coordinator.nextDeadline?.occurrence.occurrenceID
            == DeadlineFixture.observation(.threeBlocks).occurrences[2].occurrenceID)
        #expect(timer.activeEventCount == 1)
        #expect(timer.peakActiveEventCount == 1)
    }

    @Test("Generation change cancels stale timer, notification, and companion completion")
    @MainActor
    func generationCancellation() {
        let clock = DeadlineTestClock(now: DeadlineFixture.anchor)
        let timer = RecordingM3DeadlineScheduler()
        let notification = RecordingM3HeadsUpNotificationDelivery(result: .accepted, holdsCompletions: true)
        let companion = RecordingM3HeadsUpCompanionPresenter()
        let coordinator = M3DeadlineCoordinator(
            clock: { clock.now },
            scheduler: timer,
            notificationDelivery: notification,
            companionPresenter: companion
        )
        coordinator.update(DeadlineFixture.observation(.fullGap, generation: 10), at: clock.now)
        let oldToken = timer.activeToken!
        clock.now = DeadlineFixture.anchor.addingTimeInterval(300)
        #expect(timer.fireIfDue(at: clock.now))
        #expect(notification.completions.count == 1)
        #expect(companion.presentations.count == 1)

        let revised = DeadlineFixture.observation(
            .firstBlock,
            planRevision: 2,
            generation: 11
        )
        coordinator.update(revised, at: clock.now)
        #expect(notification.cancelledIdentifiers.contains(
            "gentle-loop.m3.heads-up.\(DeadlineFixture.ids[1].uuidString.lowercased()).1.10"
        ))
        #expect(companion.dismissCount >= 1)
        #expect(coordinator.notificationResult == nil)

        notification.completeNext(.accepted)
        #expect(coordinator.notificationResult == nil)
        timer.fireStale(token: oldToken)
        #expect(notification.deliveries.count == 1)
    }

    @Test("Companion timeout fires once after two seconds and stale timeouts are ignored")
    @MainActor
    func companionTimeout() {
        let clock = DeadlineTestClock(now: DeadlineFixture.anchor)
        let scheduler = RecordingM3DeadlineScheduler()
        let timeout = M3HeadsUpCompanionTimeout(clock: { clock.now }, scheduler: scheduler)
        var timeoutCount = 0
        let firstIdentity = M3DeadlineIdentity(
            occurrenceID: DeadlineFixture.ids[0],
            planRevision: 1,
            observationGeneration: 1
        )
        let secondIdentity = M3DeadlineIdentity(
            occurrenceID: DeadlineFixture.ids[1],
            planRevision: 1,
            observationGeneration: 1
        )
        timeout.start(for: firstIdentity) { timeoutCount += 1 }
        let staleToken = scheduler.activeToken!
        timeout.start(for: secondIdentity) { timeoutCount += 1 }
        scheduler.fireStale(token: staleToken)
        #expect(timeoutCount == 0)
        #expect(scheduler.activeDeadline == DeadlineFixture.anchor.addingTimeInterval(2))
        clock.now = DeadlineFixture.anchor.addingTimeInterval(2)
        #expect(scheduler.fireIfDue(at: clock.now))
        #expect(timeoutCount == 1)
    }
}

private enum DeadlineFixture {
    enum Shape: Equatable {
        case firstBlock
        case fullGap
        case shortGap
        case backToBack
        case threeBlocks
        case overlap
        case inconsistent
    }

    static let anchor = Date(timeIntervalSince1970: 1_789_376_400)
    static let dayKey = "2026-09-14"
    static let ids = (0..<4).map { index in
        UUID(uuidString: String(format: "A0700000-0000-0000-0000-%012d", index + 1))!
    }

    static func observation(
        _ shape: Shape,
        planRevision: Int = 1,
        generation: UInt64 = 1,
        availability: M3DeadlineSessionAvailability = .activeUnlocked,
        applicationState: M3DeadlineApplicationState = .foreground,
        currentState: M3ActualKind? = .idle,
        workdayStartsAt: Date? = nil
    ) -> M3DeadlineScheduleObservation {
        let specs: [(Int, Int, M3PlanKind)] = switch shape {
        case .firstBlock:
            [(10, 40, .focus)]
        case .fullGap:
            [(0, 3, .focus), (10, 40, .rest)]
        case .shortGap:
            [(0, 9, .focus), (10, 40, .rest)]
        case .backToBack:
            [(0, 10, .focus), (10, 40, .rest)]
        case .threeBlocks:
            [(0, 3, .focus), (10, 15, .rest), (20, 25, .focus)]
        case .overlap:
            [(0, 11, .focus), (10, 40, .rest)]
        case .inconsistent:
            [(0, 3, .focus), (10, 40, .rest)]
        }
        let occurrences = specs.enumerated().map { index, spec in
            M3PlannedOccurrence(
                occurrenceID: ids[index],
                dateKey: dayKey,
                planRevision: index == 1 && shape == .inconsistent ? planRevision + 1 : planRevision,
                kind: spec.2,
                startsAt: anchor.addingTimeInterval(TimeInterval(spec.0 * 60)),
                endsAt: anchor.addingTimeInterval(TimeInterval(spec.1 * 60)),
                anchorTimeZoneIdentifier: "UTC"
            )
        }
        let workday = M3WorkdaySnapshot(
            ruleID: UUID(uuidString: "A0700000-0000-0000-0000-000000000100")!,
            ruleRevision: 1,
            localDayKey: dayKey,
            startsAt: workdayStartsAt ?? anchor.addingTimeInterval(-600),
            endsAt: anchor.addingTimeInterval(7_200),
            timeZoneIdentifier: "UTC"
        )
        return M3DeadlineScheduleObservation(
            planRevision: planRevision,
            occurrences: occurrences,
            workdays: [workday],
            currentState: currentState,
            availability: availability,
            applicationState: applicationState,
            generation: generation
        )
    }

    static func singleOccurrence(
        identitySuffix: Int,
        generation: UInt64
    ) -> M3DeadlineScheduleObservation {
        let base = observation(.firstBlock, generation: generation)
        let original = base.occurrences[0]
        let occurrence = M3PlannedOccurrence(
            occurrenceID: UUID(uuidString: String(format:
                "A0700000-0000-0000-0000-%012d", identitySuffix + 1_000
            ))!,
            dateKey: original.dateKey,
            planRevision: original.planRevision,
            kind: original.kind,
            startsAt: original.startsAt,
            endsAt: original.endsAt,
            anchorTimeZoneIdentifier: original.anchorTimeZoneIdentifier
        )
        return M3DeadlineScheduleObservation(
            planRevision: base.planRevision,
            occurrences: [occurrence],
            workdays: base.workdays,
            currentState: base.currentState,
            availability: base.availability,
            applicationState: base.applicationState,
            generation: generation
        )
    }

    static func snapshotBytes(_ snapshot: M3DataSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(snapshot)
    }
}

@MainActor
private final class DeadlineTestClock {
    var now: Date

    init(now: Date) {
        self.now = now
    }
}

@MainActor
private final class RecordingM3DeadlineScheduler: M3DeadlineScheduling {
    private(set) var activeDeadline: Date?
    private(set) var activeToken: UUID?
    private(set) var activeEventCount = 0
    private(set) var peakActiveEventCount = 0
    private var activeAction: (@MainActor (UUID) -> Void)?
    private var callbacks: [UUID: @MainActor (UUID) -> Void] = [:]

    func schedule(
        at deadline: Date,
        token: UUID,
        action: @escaping @MainActor (UUID) -> Void
    ) {
        activeDeadline = deadline
        activeToken = token
        activeAction = action
        activeEventCount = 1
        peakActiveEventCount = max(peakActiveEventCount, activeEventCount)
        callbacks[token] = action
    }

    func cancel() {
        activeDeadline = nil
        activeToken = nil
        activeAction = nil
        activeEventCount = 0
    }

    func fireIfDue(at now: Date) -> Bool {
        guard let activeDeadline, activeDeadline <= now,
              let token = activeToken, let action = activeAction
        else {
            return false
        }
        cancel()
        action(token)
        return true
    }

    func fireStale(token: UUID) {
        callbacks[token]?(token)
    }
}

@MainActor
private final class RecordingM3HeadsUpNotificationDelivery: M3HeadsUpNotificationDelivering {
    let result: M3HeadsUpNotificationResult
    let holdsCompletions: Bool
    private(set) var deliveries: [M3NextDeadline] = []
    private(set) var cancelledIdentifiers: [String] = []
    private(set) var completions: [@MainActor (M3HeadsUpNotificationResult) -> Void] = []

    init(result: M3HeadsUpNotificationResult, holdsCompletions: Bool = false) {
        self.result = result
        self.holdsCompletions = holdsCompletions
    }

    func deliver(
        _ deadline: M3NextDeadline,
        completion: @escaping @MainActor (M3HeadsUpNotificationResult) -> Void
    ) {
        deliveries.append(deadline)
        if holdsCompletions {
            completions.append(completion)
        } else {
            completion(result)
        }
    }

    func cancel(identifier: String) {
        cancelledIdentifiers.append(identifier)
    }

    func completeNext(_ value: M3HeadsUpNotificationResult) {
        guard !completions.isEmpty else { return }
        completions.removeFirst()(value)
    }
}

@MainActor
private final class RecordingM3HeadsUpCompanionPresenter: M3HeadsUpCompanionPresenting {
    private(set) var presentations: [M3NextDeadline] = []
    private(set) var dismissCount = 0

    func present(_ deadline: M3NextDeadline) -> M3HeadsUpCompanionResult {
        presentations.append(deadline)
        return .shown
    }

    func dismiss() {
        dismissCount += 1
    }
}
