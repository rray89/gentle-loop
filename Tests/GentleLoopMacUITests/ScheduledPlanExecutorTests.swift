#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

/// Records what the prompt panel would show. `available` false behaves like
/// a Mac with no screen to show it on.
@MainActor final class RecordingPromptPresenter: ScheduledPromptPresenting {
    var shown: [ScheduledPromptContent] = []
    var dismissed: [String] = []
    var visiblePromptID: String?
    var available = true
    func show(_ content: ScheduledPromptContent) -> Bool {
        guard available else { return false }
        shown.append(content)
        visiblePromptID = content.id
        return true
    }
    func update(_ content: ScheduledPromptContent) -> Bool {
        guard visiblePromptID == content.id else { return false }
        shown.append(content)
        return true
    }
    func dismiss(id: String) {
        guard visiblePromptID == id else { return }
        visiblePromptID = nil
        dismissed.append(id)
    }
    var visible: ScheduledPromptContent? { shown.last { $0.id == visiblePromptID } }
    var asks: [ScheduledPromptContent] { shown.filter { $0.kind == .askToStart } }
    var headsUps: [ScheduledPromptContent] { shown.filter { $0.kind == .headsUp } }
    /// Waits for the click to be recorded; the record runs off the main thread.
    var settle: (@MainActor () async -> Void)?
    private func requireSettle() async {
        guard let settle else { Issue.record("a click with no runner to wait for"); return }
        await settle()
    }
    /// Clicks a button of the visible prompt: the panel hides, then reports
    /// it, and the click is recorded.
    func click(start: Bool) async {
        guard let content = visible else { return }
        dismiss(id: content.id)
        start ? content.onStart() : content.onSkip()
        await requireSettle()
    }
    /// Clicks Start On-Screen Rest on the visible prompt.
    func clickStartOnScreen() async {
        guard let content = visible else { return }
        dismiss(id: content.id)
        content.onStartOnScreen()
        await requireSettle()
    }
}

/// A scheduler driven by the test clock: every wake due by a time fires in order.
@MainActor final class TimedWakeScheduler: RuntimeWakeScheduling {
    final class Handle: RuntimeWakeCancellation {
        let due: Date
        let order: Int
        let action: @MainActor () async -> Void
        var cancelled = false
        var fired = false
        init(due: Date, order: Int, action: @escaping @MainActor () async -> Void) {
            self.due = due; self.order = order; self.action = action
        }
        func cancel() { cancelled = true }
    }
    let clock: NativeSessionClock
    var handles: [Handle] = []
    init(clock: NativeSessionClock) { self.clock = clock }
    func schedule(after: TimeInterval, action: @escaping @MainActor () async -> Void) -> any RuntimeWakeCancellation {
        let handle = Handle(due: clock.now.addingTimeInterval(max(0, after)), order: handles.count, action: action)
        handles.append(handle)
        return handle
    }
    func nextDue(by deadline: Date) -> Handle? {
        handles.filter { !$0.cancelled && !$0.fired && $0.due <= deadline }
            .min { ($0.due, $0.order) < ($1.due, $1.order) }
    }
}

@MainActor final class RecordingPromptNotificationCenter: ScheduledPromptNotificationServing {
    var current = ScheduledPromptNotifications.Permission.notRequested
    var requests = 0
    var sent: [(id: String, hasActions: Bool)] = []
    var removed: Set<String> = []
    func permission() async -> ScheduledPromptNotifications.Permission { current }
    func requestPermission() async { requests += 1; current = .allowed }
    func add(id: String, title: String, body: String, hasActions: Bool) async throws { sent.append((id, hasActions)) }
    func remove(id: String) { removed.insert(id) }
    /// Lets a delivery already handed over run.
    func settle() async { for _ in 0..<10 { await Task.yield() } }
}

@MainActor final class ExecutorHarness {
    let scope: M3ExecutorLaunchScope
    let admission: M3ProductionExecutorAdmission
    let root: URL
    let zone = TimeZone.current
    let day = SelectedDayPlanDate(year: 2027, month: 2, day: 11)
    let nextDay = SelectedDayPlanDate(year: 2027, month: 2, day: 12)
    let clock: NativeSessionClock
    let scheduler: TimedWakeScheduler
    let presenter = RecordingPromptPresenter()
    let windows = ScheduledBreakWindowIntegrationTests.Windows()
    var store: GentleLoopAppStore!
    /// Every runner a test installs: its prompt clicks wait for their record.
    var runner: ScheduledPlanExecutor! {
        didSet { presenter.settle = { [weak runner] in await runner?.settleResponseForTesting() } }
    }

    init() throws {
        scope = try OwnedTestScope.make()
        guard case let .owner(owner) = try M3ProductionExecutorAdmission.enter(scope: scope) else {
            throw M3ExecutorAdmissionError.unavailable
        }
        admission = owner
        root = try #require(scope.isolatedDataRoot)
        clock = NativeSessionClock(try SelectedDayPlanTime.instant(on: SelectedDayPlanDate(year: 2027, month: 2, day: 10),
                                                                   minute: 460, in: zone))
        scheduler = TimedWakeScheduler(clock: clock)
    }

    func close() async {
        runner?.shutdown()
        await store?.prepareForOrderlyShutdown()
        try? FileManager.default.removeItem(at: scope.directory)
    }

    func openStore() async throws {
        let clock = self.clock
        store = try AppBootstrap.make(configuration: .live, liveClock: { clock.read() },
            liveTimeZone: zone, liveDataStoreURL: root,
            liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(),
            liveIconPreference: .volatile(),
            liveRemindersPause: .volatile(now: { clock.read().wallTime }),
            makeID: UUID.init).store
        await store.synchronizeRuntime()
    }

    /// Completes setup and saves today's and tomorrow's workdays and today's plan.
    func setUp(_ blocks: [SelectedDayPlanBlock], mode: SelectedDayPlanStartPolicy?,
               protectedApps: Bool = false) async throws {
        try await openStore()
        var onboarding = store.onboardingProgress
        while onboarding.currentStep != .ready { onboarding.moveForward() }
        try await store.completeOnboarding(onboarding)
        let calendar = try #require(store.futureWorkdayService)
        for date in [day, nextDay] {
            try calendar.save(.init(isEnabled: true, startMinute: 540, endMinute: 1020), replacing: calendar.load(for: date))
        }
        _ = store.refreshPlanAuthority()
        try await store.reloadConfigurationFromPersistence()
        var draft = GentleLoopConfigurationDraft(store.configuration)
        if let mode { draft.defaultStartPolicy = mode }
        if protectedApps {
            draft.protectedApplications = [.init(bundleIdentifier: "com.example.protected", displayName: "Protected")]
        }
        if mode != nil || protectedApps { try await store.updateConfiguration(draft.configuration()) }
        let plans = try #require(store.planCommandService)
        _ = try plans.save(blocks: blocks, for: day, expectedRevision: 0, within: plans.workday(for: day))
    }

    func makeRunner(pollInterval: TimeInterval? = nil) {
        let monitor = SystemDeadlinePresenceMonitor(workspaceCenter: NotificationCenter(), distributedCenter: NotificationCenter(),
            systemCenter: NotificationCenter(), queryScreenLockState: { false }, readClock: { [clock] in clock.read() })
        let windows = self.windows
        runner = ScheduledPlanExecutor(store: store, scope: scope, executor: admission, clock: { [clock] in clock.read() },
            presence: monitor, scheduler: scheduler, presenter: presenter,
            makeScreen: { M3ScheduledRestScreen(producer: $0, timeZone: $1, displaySelection: $2, windows: windows) },
            pollInterval: pollInterval)
    }

    func instant(_ minute: Int, on date: SelectedDayPlanDate? = nil) throws -> Date {
        try SelectedDayPlanTime.instant(on: date ?? day, minute: minute, in: zone)
    }

    private func move(to instant: Date) {
        guard instant > clock.now else { return }
        clock.seconds += instant.timeIntervalSince(clock.now)
        clock.now = instant
    }

    /// Moves the clock forward, firing every wake on the way at its due time.
    func advance(to instant: Date) async {
        while let handle = scheduler.nextDue(by: instant) {
            move(to: handle.due)
            handle.fired = true
            await handle.action()
        }
        move(to: instant)
        while let handle = scheduler.nextDue(by: instant) {
            handle.fired = true
            await handle.action()
        }
    }

    func advance(toMinute minute: Int, on date: SelectedDayPlanDate? = nil) async throws {
        await advance(to: try instant(minute, on: date))
    }

    func editPlan(_ change: ([SelectedDayPlanBlock]) -> [SelectedDayPlanBlock]) throws {
        let plans = try #require(store.planCommandService)
        let plan = try plans.load(for: day)
        _ = try plans.save(blocks: change(plan.blocks), for: day, expectedRevision: plan.revision,
                           within: plans.workday(for: day))
        runner.calendarMayHaveChanged()
    }

    func latest() throws -> M3IsolatedLegacyHandover.PriorDay {
        let source = try #require(store.scheduledExecutionRepository)
        return try #require(try M3IsolatedLegacyHandover.latest(executor: admission, source: source))
    }

    func runSnapshot() throws -> M3DataSnapshot {
        try #require(runner.leaseForTesting).repository.loadSnapshot()
    }

    func deliveryResults() throws -> [M3NativeDeliveryResult] {
        try runSnapshot().actionEvents.filter { $0.kind == M3NativeDeliveryResult.eventKind }.compactMap {
            try $0.payload.map { try M3NativeWire.decode(M3NativeDeliveryResult.self, $0) }
        }
    }
}

@MainActor
@Suite("Planner app executes today's plan", .serialized)
struct ScheduledPlanExecutorTests {
    private func focus(_ start: Int, _ end: Int, id: UUID = UUID(), policy: SelectedDayPlanStartPolicy? = nil) -> SelectedDayPlanBlock {
        .init(id: id, kind: .focus, startMinute: start, endMinute: end, note: "", startPolicyOverride: policy)
    }
    private func rest(_ start: Int, _ end: Int, id: UUID = UUID()) -> SelectedDayPlanBlock {
        .init(id: id, kind: .rest, startMinute: start, endMinute: end, note: "")
    }

    @Test("Launch runs today's plan with no action, delivers Ask First through the panel and records it honestly")
    func autoStartAndAskDelivery() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), rest(600, 615), focus(615, 660)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        #expect(h.runner.phaseForTesting == .running)
        #expect(h.runner.statusSource.status == .running)
        #expect(h.store.scheduledExecutionOwnsReminders)

        try await h.advance(toMinute: 540)
        let ask = try #require(h.presenter.visible)
        #expect(ask.kind == .askToStart && ask.blockKind == .focus)
        // The 5-minute re-delivery is recorded as shown by the panel.
        try await h.advance(toMinute: 545)
        #expect(try h.deliveryResults().map(\.companion) == [.recorded])
        await h.presenter.click(start: true)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .focus)
        #expect(h.runner.pending == nil && h.presenter.visible == nil)
        // No screen to show the Rest's re-delivery on: recorded as unavailable, not as shown.
        h.presenter.available = false
        try await h.advance(toMinute: 606)
        #expect(try h.deliveryResults().map(\.companion) == [.recorded, .unavailable])
        #expect(Set(h.presenter.asks.map(\.id)).count == 1)
        await h.close()
    }

    @Test("A wake that comes milliseconds before the workday starts waits for the start")
    func earlyWakeAtWorkdayStart() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        let start = try h.instant(540)
        await h.advance(to: start.addingTimeInterval(-0.014))
        let wake = try #require(h.scheduler.nextDue(by: start.addingTimeInterval(0.001)))
        wake.fired = true
        await wake.action()
        #expect(M3NativeAskEpisode.current(try h.runSnapshot()) == nil)
        try await h.advance(toMinute: 541)
        #expect(h.runner.statusSource.status == .running)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .focus)
        await h.close()
    }

    @Test("A pass that crosses into the workday starts it, whichever of its readings crosses", arguments: 0..<12)
    func passCrossesWorkdayStart(readsBefore: Int) async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        await h.advance(to: try h.instant(540).addingTimeInterval(-0.014))
        h.clock.jump = (readsBefore, 0.02)
        h.runner.producerForTesting?.reconcile()
        h.clock.jump = nil
        try await h.advance(toMinute: 541)
        #expect(h.runner.statusSource.status == .running)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .focus)
        await h.close()
    }

    @Test("A prompt with no display goes out as a notification that can start the block, or as a card once a display returns")
    func notificationWhenNoCard() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), rest(600, 615), focus(615, 660)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        let center = RecordingPromptNotificationCenter()
        let notifications = ScheduledPromptNotifications(center: center)
        h.runner.promptNotifications = notifications
        await notifications.refresh()
        h.presenter.available = false
        h.runner.start()

        // Not allowed yet: nothing is sent and macOS is not asked.
        try await h.advance(toMinute: 540)
        await center.settle()
        #expect(center.sent.isEmpty && center.requests == 0)

        await notifications.requestPermission()
        try await h.advance(toMinute: 545)
        await center.settle()
        let ask = try #require(center.sent.last)
        #expect(ask.hasActions)
        #expect(try h.deliveryResults().last?.notification == .accepted)
        #expect(try h.deliveryResults().last?.companion == .unavailable)
        notifications.respond(requestIdentifier: "another prompt",
                              actionIdentifier: ScheduledPromptNotifications.startActionIdentifier)
        #expect(h.runner.pending != nil)
        notifications.respond(requestIdentifier: ask.id,
                              actionIdentifier: ScheduledPromptNotifications.startActionIdentifier)
        await h.runner.settleResponseForTesting()
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .focus)
        #expect(center.removed.contains(ask.id))

        // The Rest's Ask: a display returns, so its card replaces the notification.
        try await h.advance(toMinute: 600)
        await center.settle()
        let rest = try #require(center.sent.last)
        #expect(rest.id != ask.id)
        h.presenter.available = true
        h.runner.displaysChanged()
        #expect(h.presenter.visible?.blockKind == .rest)
        #expect(center.removed.contains(rest.id))
        await h.close()
    }

    /// One harness run of a Rest's Ask First prompt answered with Start then
    /// an immediate Switch to On-Screen Rest, or with Start On-Screen Rest.
    private struct RestStart {
        let modeAfterStart: ScheduledRestPresentationMode?
        let opened: Int
        let closed: Int
        let offersOnScreenStart: [ScheduledPromptBlockKind: Bool]
        let intervals: [String]
        let eventKinds: [String]
        let nextAskBlock: ScheduledPromptBlockKind?
    }

    private func startRest(onScreenButton: Bool, ids: [UUID]) async throws -> RestStart {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600, id: ids[0]), rest(600, 615, id: ids[1]), focus(615, 660, id: ids[2])],
                          mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        let focusAsk = try #require(h.presenter.visible)
        await h.presenter.click(start: true)
        try await h.advance(toMinute: 600)
        let restAsk = try #require(h.presenter.visible)
        #expect(restAsk.kind == .askToStart && restAsk.blockKind == .rest)
        let controller = h.runner.restPresentation
        if onScreenButton {
            await h.presenter.clickStartOnScreen()
        } else {
            await h.presenter.click(start: true)
            #expect(controller.restPresentationMode == .offScreen)
            controller.toggleRestPresentation()
        }
        let mode = controller.restPresentationMode
        let rest = try #require(M3NativeAskEpisode.current(try h.runSnapshot()))
        #expect(rest.kind == .rest && rest.plannedOccurrenceID == ids[1])
        #expect(h.runner.pending == nil)
        let opened = h.windows.opened.count, closed = h.windows.closed.count
        // The Rest ends at its planned end either way.
        try await h.advance(toMinute: 615)
        #expect(controller.restPresentationMode == nil)
        try await h.advance(toMinute: 616)
        let snapshot = try h.runSnapshot()
        let base = try h.instant(0)
        let intervals = snapshot.actualIntervals.sorted { $0.startedAt < $1.startedAt }.map {
            "\($0.kind)|\($0.reasonCode)|\($0.plannedOccurrenceID?.uuidString ?? "-")|\($0.startedAt.timeIntervalSince(base))|"
                + "\($0.endedAt.map { String($0.timeIntervalSince(base)) } ?? "open")"
        }
        let result = RestStart(modeAfterStart: mode, opened: opened, closed: closed,
                               offersOnScreenStart: [.focus: focusAsk.offersOnScreenStart,
                                                     .rest: restAsk.offersOnScreenStart],
                               intervals: intervals, eventKinds: snapshot.actionEvents.map(\.kind).sorted(),
                               nextAskBlock: h.presenter.visible?.blockKind)
        await h.close()
        return result
    }

    @Test("Start On-Screen Rest leaves the same records and state as Start then Switch to On-Screen Rest, with no cover")
    func startOnScreenRestMatchesStartThenSwitch() async throws {
        let ids = [UUID(), UUID(), UUID()]
        let switched = try await startRest(onScreenButton: false, ids: ids)
        let direct = try await startRest(onScreenButton: true, ids: ids)
        #expect(switched.modeAfterStart == .onScreen && direct.modeAfterStart == .onScreen)
        // Start then Switch opened and closed the cover; the new button never shows it.
        #expect(switched.opened == 1 && switched.closed == 1)
        #expect(direct.opened == 0 && direct.closed == 0)
        #expect(direct.intervals == switched.intervals)
        #expect(direct.eventKinds == switched.eventKinds)
        // The Focus after the Rest follows it directly, as it does after a plain Start.
        #expect(direct.intervals.last?.hasPrefix("focus|nativeTransition|") == true, "\(direct.intervals)")
        #expect(direct.nextAskBlock == nil && switched.nextAskBlock == nil)
        // Only a Rest's prompt offers it.
        #expect(direct.offersOnScreenStart == [.focus: false, .rest: true])
    }

    @Test("Protected Apps do not block execution, and the Settings default runs with a per-block override")
    func protectedAppsAndPolicies() async throws {
        let h = try ExecutorHarness()
        let asked = UUID(), after = UUID()
        try await h.setUp([focus(540, 600), rest(600, 615), focus(625, 660, id: asked, policy: .askFirst),
                           focus(670, 700, id: after)],
                          mode: .automatic, protectedApps: true)
        #expect(!h.store.configuration.protectedApplications.isEmpty)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try #require(h.runner.phaseForTesting == .running, "\(String(describing: h.runner.statusSource.status))")
        try await h.advance(toMinute: 541)
        // Auto Start from Settings: the Focus starts with no prompt. A block
        // at the workday start has no advance heads-up.
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .focus)
        #expect(h.presenter.shown.isEmpty)
        try await h.advance(toMinute: 601)
        #expect(h.windows.opened.count == 1)
        // The next block's own Ask First override now governs the run.
        let audit = try #require(try M3NativeReceiptAuthority.audit(try h.runSnapshot()))
        #expect(audit.context.globalPolicy?.mode == .askFirst)
        try await h.advance(toMinute: 621)
        #expect(h.presenter.headsUps.count == 1)
        #expect(h.presenter.visible?.kind == .headsUp)
        #expect(try h.deliveryResults().map(\.companion).contains(.recorded))
        try await h.advance(toMinute: 625)
        #expect(h.presenter.visible?.kind == .askToStart)
        #expect(h.presenter.asks.count == 1)
        await h.presenter.click(start: true)
        try await h.advance(toMinute: 626)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.plannedOccurrenceID == asked)
        // Back to the Settings default for the block without an override.
        try await h.advance(toMinute: 671)
        #expect(Set(h.presenter.asks.map(\.id)).count == 1)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.plannedOccurrenceID == after)
        await h.close()
    }

    @Test("A future block edited while running is followed; started blocks stay read-only and elapsed ones are not replayed")
    func editFutureBlockWhileRunning() async throws {
        let h = try ExecutorHarness()
        let first = UUID(), later = UUID()
        try await h.setUp([focus(540, 600, id: first), rest(600, 615), focus(615, 660, id: later)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        await h.presenter.click(start: true)
        try await h.advance(toMinute: 545)
        // A started block stays read-only, except the end of the Focus in
        // progress (ExtendFocusInProgressTests): moving its start is refused.
        #expect(throws: (any Error).self) {
            try h.editPlan { $0.map { $0.id == first ? self.focus(545, 600, id: first) : $0 } }
        }
        try h.editPlan { $0.map { $0.id == later ? self.focus(630, 660, id: later) : $0 } }
        try await h.advance(toMinute: 545)
        #expect(h.runner.leaseForTesting?.generation == 1)
        #expect(!h.runner.resegmentPending)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .focus)
        func asks() -> Int { Set(h.presenter.asks.map(\.id)).count }
        let asksBefore = asks()
        try await h.advance(toMinute: 601)
        #expect(asks() == asksBefore + 1) // the Rest at 600
        #expect(h.presenter.visible?.blockKind == .rest)
        await h.presenter.click(start: true)
        try await h.advance(toMinute: 620)
        #expect(asks() == asksBefore + 1) // nothing at the old 615
        try await h.advance(toMinute: 630)
        #expect(asks() == asksBefore + 2)
        #expect(h.presenter.visible?.blockKind == .focus)
        await h.close()
    }

    @Test("An edit during a Rest is applied when the Rest ends, with one rest screen")
    func editDuringRest() async throws {
        let h = try ExecutorHarness()
        let later = UUID()
        try await h.setUp([focus(540, 600), rest(600, 615), focus(615, 660), focus(700, 730, id: later)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 605)
        #expect(h.windows.opened.count == 1)
        try h.editPlan { $0.map { $0.id == later ? self.focus(710, 730, id: later) : $0 } }
        try await h.advance(toMinute: 606)
        #expect(h.runner.resegmentPending)
        #expect(h.runner.leaseForTesting?.generation == 0)
        try await h.advance(toMinute: 616)
        #expect(!h.runner.resegmentPending)
        #expect(h.runner.leaseForTesting?.generation == 1)
        #expect(h.windows.opened.count == 1 && h.windows.closed == h.windows.opened)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .focus)
        await h.close()
    }

    @Test("Today's end moved while running re-segments the run; today's start stays fixed", arguments: [700, 1_100])
    func moveTodayEnd(endMinute: Int) async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), rest(600, 615)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 620)
        let calendar = try #require(h.store.futureWorkdayService)
        #expect(throws: FutureWorkdayError.startFixed) {
            try calendar.save(.init(isEnabled: true, startMinute: 560, endMinute: 1_020), replacing: calendar.load(for: h.day))
        }
        #expect(throws: FutureWorkdayError.endInPast) {
            try calendar.save(.init(isEnabled: true, startMinute: 540, endMinute: 620), replacing: calendar.load(for: h.day))
        }
        try calendar.save(.init(isEnabled: true, startMinute: 540, endMinute: endMinute), replacing: calendar.load(for: h.day))
        h.runner.calendarMayHaveChanged()
        try await h.advance(toMinute: 621)
        #expect(!h.runner.resegmentPending)
        #expect(h.runner.leaseForTesting?.generation == 1)
        let audit = try #require(try M3NativeReceiptAuthority.audit(try h.runSnapshot()))
        let end = audit.origin.coverage.days.first { $0.dateKey == h.day.storageKey }?.workday?.endsAt
        #expect(end == (try h.instant(endMinute)))
        try await h.advance(toMinute: 1_021)
        for _ in 0..<50 where h.runner.phaseForTesting != .waitingForNextDay { await Task.yield() }
        if endMinute < 1_021 {
            #expect(h.runner.phaseForTesting == .waitingForNextDay)
        } else {
            #expect(h.runner.phaseForTesting == .running)
        }
        await h.close()
    }

    @Test("An edit while an Ask waits is applied after the answer, and the Ask is not shown again")
    func editWhilePromptPending() async throws {
        let h = try ExecutorHarness()
        let later = UUID()
        try await h.setUp([focus(540, 600), rest(600, 615), focus(615, 660, id: later)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        #expect(h.runner.pending != nil)
        try h.editPlan { $0.map { $0.id == later ? self.focus(620, 660, id: later) : $0 } }
        try await h.advance(toMinute: 541)
        #expect(h.runner.resegmentPending && h.runner.leaseForTesting?.generation == 0)
        let asks = Set(h.presenter.asks.map(\.id)).count
        await h.presenter.click(start: true)
        try await h.advance(toMinute: 541)
        #expect(!h.runner.resegmentPending && h.runner.leaseForTesting?.generation == 1)
        try await h.advance(toMinute: 560)
        #expect(Set(h.presenter.asks.map(\.id)).count == asks)
        #expect(h.presenter.visible == nil)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .focus)
        await h.close()
    }

    @Test("Pausing today lets the block finish, then nothing runs; resuming skips the block in progress; tomorrow resets")
    func pauseToday() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), rest(600, 615), focus(615, 660), rest(660, 670), focus(670, 700)],
                          mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 550)
        h.store.remindersPause.pauseToday()
        #expect(h.runner.statusSource.status == .remindersPausedToday)
        #expect(h.runner.phaseForTesting == .running)
        try await h.advance(toMinute: 605)
        #expect(h.runner.phaseForTesting == .paused)
        #expect(h.windows.opened.isEmpty)
        let closed = try h.latest()
        #expect(closed.status == .cleanExit)
        let focusEnd = try h.instant(600)
        #expect(closed.snapshot.actualIntervals.contains { $0.kind == .focus && $0.endedAt == focusEnd })
        #expect(!closed.snapshot.actualIntervals.contains { $0.kind == .rest })

        try await h.advance(toMinute: 620)
        h.store.remindersPause.resumeToday()
        try await h.advance(toMinute: 640)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .idle)
        #expect(h.windows.opened.isEmpty)
        try await h.advance(toMinute: 661)
        #expect(h.runner.phaseForTesting == .running)
        #expect(h.windows.opened.count == 1)

        // A pause with nothing in progress closes at once and lapses tomorrow.
        try await h.advance(toMinute: 705)
        h.store.remindersPause.pauseToday()
        #expect(h.runner.phaseForTesting == .paused)
        try await h.advance(toMinute: 541, on: h.nextDay)
        #expect(!h.store.remindersPause.isPausedToday)
        #expect(h.runner.phaseForTesting == .running)
        #expect(h.runner.leaseForTesting?.day == h.nextDay.storageKey)
        await h.close()
    }

    @Test("Resuming today after the plan changed during the pause skips the Focus in progress and starts the next block",
          arguments: [SelectedDayPlanStartPolicy.automatic, .askFirst])
    func resumeAfterEditDuringPause(mode: SelectedDayPlanStartPolicy) async throws {
        let h = try ExecutorHarness()
        let lastRest = UUID()
        try await h.setUp([focus(540, 600), rest(600, 615), focus(615, 660), rest(700, 710, id: lastRest)],
                          mode: mode)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 550)
        h.store.remindersPause.pauseToday()
        try await h.advance(toMinute: 625)
        #expect(h.runner.phaseForTesting == .paused)
        let closed = try h.latest()
        #expect(closed.status == .cleanExit && closed.generation == 0)
        // An edit of an unrelated later block, made while nothing runs.
        try h.editPlan { $0.map { $0.id == lastRest ? .init(id: $0.id, kind: .rest, startMinute: 700, endMinute: 715,
                                                              note: "", startPolicyOverride: nil) : $0 } }
        try await h.advance(toMinute: 630)
        let asksBeforeResume = h.presenter.asks.count
        h.store.remindersPause.resumeToday()
        try await h.advance(toMinute: 640)
        try #require(h.runner.phaseForTesting == .running, "\(String(describing: h.runner.phaseForTesting))")
        // The changed plan opened a new run, so this is its first policy save.
        #expect(try h.latest().generation == 1)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .idle)
        #expect(h.windows.opened.isEmpty)
        #expect(h.presenter.asks.count == asksBeforeResume, "the skipped block was asked")
        try await h.advance(toMinute: 701)
        #expect(h.runner.phaseForTesting == .running)
        if mode == .automatic {
            #expect(h.windows.opened.count == 1)
            #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.plannedOccurrenceID == lastRest)
        } else {
            #expect(h.presenter.visible?.kind == .askToStart && h.presenter.visible?.blockKind == .rest)
            #expect(h.runner.pending?.occurrenceID == lastRest)
        }
        await h.close()
    }

    @Test("The legacy runtime delivers no routine, schedule or Pause controls for the executed plan")
    func noLegacyDoubleDelivery() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), rest(600, 615)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        for minute in [560, 600, 610, 650] {
            try await h.advance(toMinute: minute)
            await h.store.synchronizeRuntime()
            #expect(h.store.sessionState.pendingRoutineRest == nil)
            #expect(h.store.sessionState.activeIntent == nil)
            #expect(h.store.sessionState.pendingScheduleOccurrence == nil)
        }
        let controls = h.store.status().controls
        #expect(!controls.contains(.pause) && !controls.contains(.resume) && !controls.contains(.stopToday))
        // The old Pause control becomes today's pause.
        _ = await h.store.send(.pauseReminders)
        #expect(h.store.remindersPause.isPausedToday)
        #expect(h.store.sessionState.automation == .running)
        await h.close()
    }

    @Test("A day started by the two-process build resumes once from its selection, which is then removed")
    func migrationFromSelection() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600), rest(600, 615), focus(615, 660)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 545)
        let lineage = try #require(try M3NativeReceiptAuthority.audit(h.runSnapshot())).origin.lineageID
        h.runner.shutdown()
        await h.store.prepareForOrderlyShutdown()
        let request = h.scope.scheduledRestSelectionURL.deletingLastPathComponent()
            .appending(path: "scheduled-rest-request.json")
        try JSONEncoder().encode(SelectedDayPlanStartPolicy.automatic).write(to: h.scope.scheduledRestSelectionURL)
        try JSONEncoder().encode(SelectedDayPlanStartPolicy.automatic).write(to: request)

        try await h.advance(toMinute: 550)
        try await h.openStore()
        h.makeRunner()
        h.runner.start()
        #expect(h.runner.phaseForTesting == .running)
        #expect(h.runner.leaseForTesting?.generation == 0)
        #expect(try #require(try M3NativeReceiptAuthority.audit(h.runSnapshot())).origin.lineageID == lineage)
        #expect(!FileManager.default.fileExists(atPath: h.scope.scheduledRestSelectionURL.path))
        #expect(!FileManager.default.fileExists(atPath: request.path))
        await h.close()
    }

    private func relaunch(_ h: ExecutorHarness, atMinute minute: Int) async throws {
        h.runner.shutdown()
        await h.store.prepareForOrderlyShutdown()
        try await h.advance(toMinute: minute)
        try await h.openStore()
        h.makeRunner()
        h.runner.start()
    }

    @Test("An Ask left unanswered at a quit is asked again after the relaunch, never started silently")
    func unansweredAskIsAskedAgainAfterRelaunch() async throws {
        let h = try ExecutorHarness()
        let asked = UUID()
        // The next block's own policy is already the run's when it closes.
        try await h.setUp([focus(540, 600, id: asked), focus(600, 660, policy: .automatic)], mode: .askFirst)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 540)
        #expect(h.runner.pending?.occurrenceID == asked)

        try await relaunch(h, atMinute: 543)
        #expect(h.runner.phaseForTesting == .running)
        #expect(h.runner.pending?.occurrenceID == asked)
        #expect(h.presenter.visible?.kind == .askToStart)
        #expect(try !h.runSnapshot().actualIntervals.contains { $0.plannedOccurrenceID == asked })
        await h.presenter.click(start: true)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.plannedOccurrenceID == asked)

        // Started, it goes on after another relaunch without a new Ask.
        let asks = h.presenter.asks.count
        try await relaunch(h, atMinute: 550)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.plannedOccurrenceID == asked)
        #expect(h.presenter.asks.count == asks)
        await h.close()
    }

    @Test("After Focus Now ends a Rest early, a relaunch or a plan edit keeps the day running and does not reopen that Rest",
          arguments: [true, false])
    func focusNowSurvivesReopening(relaunches: Bool) async throws {
        let h = try ExecutorHarness()
        let ended = UUID(), next = UUID()
        try await h.setUp([focus(540, 600), rest(600, 640, id: ended), focus(640, 700, id: next)], mode: .automatic)
        try await h.advance(toMinute: 530)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 610)
        let producer = try #require(h.runner.producer)
        let controls = try #require(try producer.askRestControls())
        try producer.restAction(.focusNow(token: controls.token))
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .focus)
        let screens = h.windows.opened.count

        if relaunches {
            try await relaunch(h, atMinute: 615)
        } else {
            try h.editPlan { $0.map { $0.id == next ? focus(640, 690, id: next) : $0 } }
            try await h.advance(toMinute: 615)
        }
        #expect(h.runner.phaseForTesting == .running)
        #expect(h.runner.statusSource.status == .running)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.kind == .idle)
        #expect(h.windows.opened.count == screens)

        try await h.advance(toMinute: 640)
        #expect(M3NativeAskEpisode.current(try h.runSnapshot())?.plannedOccurrenceID == next)
        await h.close()
    }

    @Test("After today's workday the next workday follows without a relaunch")
    func followsNextWorkday() async throws {
        let h = try ExecutorHarness()
        try await h.setUp([focus(540, 600)], mode: .automatic)
        try await h.advance(toMinute: 1000)
        h.makeRunner()
        h.runner.start()
        try await h.advance(toMinute: 1021)
        // The producer reports the ended workday asynchronously.
        for _ in 0..<50 where h.runner.phaseForTesting != .waitingForNextDay { await Task.yield() }
        #expect(h.runner.phaseForTesting == .waitingForNextDay)
        if case .waitingForNextWorkday = h.runner.statusSource.status {} else {
            Issue.record("status \(String(describing: h.runner.statusSource.status))")
        }
        try await h.advance(toMinute: 545, on: h.nextDay)
        for _ in 0..<50 where h.runner.phaseForTesting != .running { await Task.yield() }
        #expect(h.runner.phaseForTesting == .running)
        #expect(h.runner.leaseForTesting?.day == h.nextDay.storageKey)
        await h.close()
    }
}
#endif
