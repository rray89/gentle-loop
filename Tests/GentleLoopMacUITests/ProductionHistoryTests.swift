import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("A01 production Settings and recovery", .serialized)
@MainActor
struct ProductionHistoryTests {
    // These cases inspect private live actors or use the manual-root Debug
    // argument. Portable production execution is tested without those hooks.
    #if DEBUG
    @Test("A prepared physical manual root reopens through the GUI argument resolver with fixed or real clock", arguments: [false, true])
    func preparedManualRootStartup(realClock: Bool) async throws {
        let root = URL(fileURLWithPath: "/private/tmp").appending(path: "gentle-loop-history-production-check-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let systemClock = SystemClockSource()
        let fixedReading = ClockReading(wallTime: ISO8601DateFormatter().date(from: "2026-09-18T18:00:00Z")!,
            continuousTime: .init(scopeID: UUID(), seconds: 1_000))
        let prepared = try AppBootstrap.make(configuration: .live, liveClock: { fixedReading },
            liveTimeZone: TimeZone(identifier: "America/Vancouver")!, liveDataStoreURL: root,
            liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(), makeID: UUID.init)
        await prepared.store.prepareForOrderlyShutdown()
        let arguments = ["Gentle Loop", "--gl-history-production-check-root", root.path]
        let configuration = try AppLaunchConfiguration.resolve(arguments: arguments, allowsFixtures: true)
        let resolved = try #require(try LiveDataStoreRoot.productionHistoryCheckURL(arguments: arguments))
        #expect(configuration == .live)
        #expect(resolved.path == root.path)
        let reopened = try AppBootstrap.make(configuration: configuration,
            liveClock: { realClock ? systemClock.read() : fixedReading },
            liveTimeZone: .autoupdatingCurrent, liveDataStoreURL: resolved,
            liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(), makeID: UUID.init)
        #expect(reopened.store.dataStoreURL?.path == root.path)
        #expect(reopened.store.historyRepositoryForTesting?.rootAdmission?.stamp.generation == 1)
        await reopened.store.prepareForOrderlyShutdown()
    }

    @Test("An overdue Focus still finishes if the user opens Clear History after the weekend")
    func delayedFocusCompletion() async throws {
        let f = try ProductionHistoryFixture()
        defer { f.remove() }
        _ = await f.app.send(.startFocus)
        let focus = try #require(f.app.sessionState.activeIntent)
        f.advanceClock(by: 7 * 24 * 60 * 60)
        let model = f.app.makeHistorySettingsModel()
        await model.openPreview()
        let preview = try #require(model.preview, Comment(rawValue: model.error ?? model.unavailableReason))
        #expect(focus.plannedEnd <= preview.retention.historyClearedBefore)
        await model.confirm()
        #expect(model.result == nil && model.error?.contains("changed") == true)
        #expect(try f.repository.loadSnapshot().retentionState == nil)
        #expect(f.app.sessionState.activeIntent?.id != focus.id)
        await model.openPreview()
        await model.confirm()
        try #require(model.result != nil, Comment(rawValue: model.error ?? "clear failed"))
        let saved = try f.repository.loadSnapshot()
        #expect(!saved.actualIntervals.contains { $0.executionID == focus.id })
    }

    @Test("Requests queued during held maintenance cannot forward cached work into resumed or successor actors", arguments: [false, true])
    func queuedApplicationRequests(stale: Bool) async throws {
        let f = try ProductionHistoryFixture(); defer { f.remove() }
        _ = await f.app.send(.startFocus)
        // Queued action payloads are valid work with positive elapsed time.
        f.advanceClock(by: 60)
        let model = f.app.makeHistorySettingsModel()
        await model.openPreview(); try #require(model.preview != nil)
        if stale {
            var changed = GentleLoopConfigurationDraft(f.app.configuration); changed.appearance = .dark
            try await f.app.updateConfiguration(changed.configuration())
        }
        let original = try f.repository.loadSnapshot()
        let hold = HistoryMaintenanceHold()
        f.app.historySuspensionForTesting = { await hold.suspend() }
        f.app.operationQueuedForTesting = { hold.queued() }
        let clear = Task { await model.confirm() }
        await hold.waitForSuspension()
        var draft = GentleLoopConfigurationDraft(f.app.configuration)
        draft.appearance = draft.appearance == .dark ? .light : .dark
        let configuration = try draft.configuration()
        var progress = f.app.onboardingProgress
        progress.launchAtLoginEnabled.toggle()
        let onboarding = progress
        let configurationRequest = Task { () -> Bool in
            do { try await f.app.updateConfiguration(configuration); return true } catch { return false }
        }
        let onboardingRequest = Task { () -> Bool in
            do { try await f.app.saveOnboardingProgress(onboarding); return true } catch { return false }
        }
        let savedWorkday = f.app.configuration.withNextRevision(workdayCalendar: WorkdayCalendar(
            anchorTimeZoneIdentifier: "Asia/Tokyo", baselineRules: f.app.configuration.workdayRules
        ))
        let adoptionRequest = Task { await f.app.adoptCommittedWorkdayConfiguration(savedWorkday) }
        let actionRequest = Task { await f.app.send(.pauseReminders) }
        let runtimeRequest = Task { await f.app.synchronizeRuntime() }
        let visibilityRequest = Task { await f.app.updateBreakPresentationVisibility(true) }
        let presence = SystemPresenceBoundary(reading: f.reading, deadlinePresence: .away, observationPresence: .away)
        let presenceRequest = Task { await f.app.synchronizePresenceBoundary(presence) }
        let resetRequest = Task { await f.app.completePendingResetRecovery() }
        let reloadRequest = Task { () -> Bool in
            do { try await f.app.reloadConfigurationFromPersistence(); return true } catch { return false }
        }
        var completion = onboarding; completion.currentStep = .ready
        let completionProgress = completion
        let completionRequest = Task { () -> Bool in
            do { try await f.app.completeOnboarding(completionProgress); return true } catch { return false }
        }
        await hold.waitForQueued(9)
        #expect(await !completionRequest.value, "Onboarding completion submitted during maintenance rejects before its first write")
        hold.release()
        await clear.value
        if stale {
            try #require(model.result == nil && !model.requiresRecovery && model.error?.contains("changed") == true)
        } else { try #require(model.result != nil, Comment(rawValue: model.error ?? "clear failed")) }
        #expect(await !configurationRequest.value)
        #expect(await !onboardingRequest.value)
        #expect(await !adoptionRequest.value)
        #expect(await !reloadRequest.value)
        #expect(await !resetRequest.value)
        _ = await actionRequest.value
        await runtimeRequest.value; await visibilityRequest.value
        await presenceRequest.value
        let persisted = try f.repository.loadSnapshot()
        let backup = try stale ? original : M3HistoryFiles(root: f.root).verifiedBackup()
        #expect(persisted == backup, "Rejected queued requests must not write after clear's exact verified result")
        #expect(f.app.sessionState.activeIntent?.kind == .focus)
        // Newly submitted work uses the successor normally.
        try await f.app.updateConfiguration(configuration)
        try await f.app.saveOnboardingProgress(onboarding)
        // Closing an Actual requires positive elapsed time; a frozen clock
        // would test the unrelated zero-duration persistence rejection.
        f.advanceClock(by: 60)
        _ = await f.app.send(.pauseReminders)
        #expect(f.app.configuration == configuration)
        #expect(f.app.onboardingProgress.launchAtLoginEnabled == onboarding.launchAtLoginEnabled)
        #expect(f.app.sessionState.activeIntent == nil)
        #expect(f.app.sessionState.automation == .paused(until: .indefinitely))
    }

    @Test("An invalidated history preview adopts a committed Workday edit from disk")
    func staleClearReloadsCommittedWorkday() async throws {
        let fixture = try ProductionHistoryFixture()
        defer { fixture.remove() }
        let model = fixture.app.makeHistorySettingsModel()
        await model.openPreview()
        try #require(model.preview != nil)
        let editor = FutureWorkdayService(repository: fixture.repository,
            clock: { fixture.reading.wallTime }, timeZone: fixture.zone)
        let original = try editor.load(for: fixture.tomorrow)
        let extended = SelectedDayPlanWorkday(isEnabled: true,
            startMinute: original.workday.startMinute, endMinute: original.workday.endMinute + 1)
        let committed = try editor.save(extended, replacing: original)
        try #require(fixture.app.configuration != committed)

        let hold = HistoryMaintenanceHold()
        fixture.app.historySuspensionForTesting = { await hold.suspend() }
        fixture.app.operationQueuedForTesting = { hold.queued() }
        let clear = Task { await model.confirm() }
        await hold.waitForSuspension()
        let queuedCallback = Task { await fixture.app.adoptCommittedWorkdayConfiguration(committed) }
        await hold.waitForQueued(1)
        hold.release()
        await clear.value
        #expect(await !queuedCallback.value)
        #expect(model.error?.contains("changed") == true && !model.requiresRecovery)
        #expect(fixture.app.configuration == committed)
        #expect(try editor.load(for: fixture.tomorrow).workday == extended)
    }

    @Test("Held maintenance offers no popover control and only Quit in the footer, since send(_:) honours only Quit")
    func heldMaintenanceOffersNoControl() async throws {
        let f = try ProductionHistoryFixture(); defer { f.remove() }
        let model = f.app.makeHistorySettingsModel()
        await model.openPreview(); try #require(model.preview != nil)
        #expect(!f.app.status().controls.isEmpty)
        let hold = HistoryMaintenanceHold()
        f.app.historySuspensionForTesting = { await hold.suspend() }
        let clear = Task { await model.confirm() }
        await hold.waitForSuspension()
        #expect(f.app.status().controls.isEmpty)
        #expect(f.app.status().protectionSuppression == nil)
        // The footer keeps Quit, which send(_:) still honours, and drops
        // the window actions it would refuse.
        #expect(popoverFooterActions(f.app) == [.quit])
        hold.release(); await clear.value
        try #require(model.result != nil, Comment(rawValue: model.error ?? "clear failed"))
        #expect(!f.app.status().controls.isEmpty)
        #expect(popoverFooterActions(f.app) == [.openToday, .openSettings, .quit])
    }

    @Test("Quit and orderly shutdown remain admitted while maintenance owns the queue", arguments: [false, true])
    func queuedTermination(shutdown: Bool) async throws {
        let f = try ProductionHistoryFixture(); defer { f.remove() }
        let model = f.app.makeHistorySettingsModel()
        await model.openPreview(); try #require(model.preview != nil)
        let hold = HistoryMaintenanceHold()
        f.app.historySuspensionForTesting = { await hold.suspend() }
        f.app.operationQueuedForTesting = { hold.queued() }
        let clear = Task { await model.confirm() }
        await hold.waitForSuspension()
        let termination = Task { () -> [PlatformEffect] in
            if shutdown { await f.app.prepareForOrderlyShutdown(); return [] }
            return await f.app.send(.quit)
        }
        await hold.waitForQueued(1)
        hold.release(); await clear.value
        try #require(model.result != nil, Comment(rawValue: model.error ?? "clear failed"))
        let effects = await termination.value
        if !shutdown { #expect(effects == [.terminate]); await f.app.prepareForOrderlyShutdown() }
        try f.relaunch()
        #expect(f.repository.rootAdmission?.stamp.generation == 2)
        #expect(try f.repository.loadSnapshot().retentionState != nil)
    }

    @Test("Production engine uses a physical private-tmp root through the same writer")
    func physicalTemporaryRoot() throws {
        let f = try ProductionHistoryFixture(parent: URL(fileURLWithPath: "/private/tmp")); defer { f.remove() }
        let owner = try #require(f.repository.rootAdmission)
        let ownership = try M3ProductionHistoryOwnership(admission: owner)
        let service = M3HistoryRetention(repository: f.repository, ownership: ownership)
        defer { try? service.repository.shutdown(); try? service.repository.rootAdmission?.close() }
        _ = try service.commit(service.preview(at: f.reading.wallTime))
    }
    @Test("Manual root override is explicit, absent-root safe and rejects aliases or arbitrary folders")
    func manualRootBoundary() throws {
        let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-history-production-check-\(UUID().uuidString)")
        let flag = "--gl-history-production-check-root"
        #expect(try LiveDataStoreRoot.productionHistoryCheckURL(arguments: ["Gentle Loop"]) == nil)
        #expect(try LiveDataStoreRoot.productionHistoryCheckURL(arguments: ["Gentle Loop", flag, root.path])?.path == root.path)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        for arguments in [[flag], [flag, root.path, flag, root.path], [flag, "/Users/someone"], [flag, "/private/tmp/gentle-loop-shared"],
                          [flag, root.lastPathComponent], [flag, "/private/tmp/./" + root.lastPathComponent],
                          [flag, "/private/tmp/../tmp/" + root.lastPathComponent]] {
            #expect(throws: (any Error).self) { _ = try LiveDataStoreRoot.productionHistoryCheckURL(arguments: arguments) }
        }
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: URL(fileURLWithPath: "/private/tmp"))
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: (any Error).self) { _ = try LiveDataStoreRoot.productionHistoryCheckURL(arguments: [flag, root.path]) }
        #expect(!M3HistoryFiles.hasPhysicalPath(root))
        #expect(!M3HistoryFiles.hasPhysicalPath(root.appending(path: ".")))
    }

    #endif

    @Test("Real multi-UUID session codec accepts map order only, preserves unchanged bytes and rejects hidden or changed values")
    func multiCommandCodec() throws {
        let sample = try RetentionTestData.historySnapshot()
        let original = try JSONDecoder().decode(SessionSnapshot.self, from: sample.runtime!.session!)
        var state = original.state
        let ids = [UUID(), UUID(), UUID()]
        state.commandResultsByID = Dictionary(uniqueKeysWithValues: ids.map { ($0, SessionCommandResult.applied) })
        let snapshot = SessionSnapshot(state: state, lastDurableObservation: original.lastDurableObservation,
            greatestTrustedWallTime: original.greatestTrustedWallTime, processLifecycle: .running,
            timeZoneIdentifier: original.timeZoneIdentifier)
        let stable = try M3HistoryFiles.encode(snapshot)
        #expect(try M3HistoryFiles.encode(JSONDecoder().decode(SessionSnapshot.self, from: stable)) == stable)
        var object = try #require(try JSONSerialization.jsonObject(with: stable) as? [String: Any])
        var jsonState = try #require(object["state"] as? [String: Any])
        let pairs = try #require(jsonState["commandResultsByID"] as? [Any])
        let reordered = stride(from: pairs.count - 2, through: 0, by: -2).flatMap { [pairs[$0], pairs[$0 + 1]] }
        jsonState["commandResultsByID"] = reordered; object["state"] = jsonState
        let legacyOrder = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        #expect(try M3RetentionPayloadInspection.strictDecode(SessionSnapshot.self, from: legacyOrder) == snapshot)
        #expect(try M3HistoryRetention.sanitizedSession(legacyOrder, cutoff: .distantPast) == legacyOrder)
        for duplicate in [pairs[0] as! String, (pairs[0] as! String).lowercased()] {
            jsonState["commandResultsByID"] = pairs + [duplicate, pairs[1]]
            object["state"] = jsonState
            let bytes = try JSONSerialization.data(withJSONObject: object)
            #expect(throws: (any Error).self) { _ = try M3RetentionPayloadInspection.strictDecode(SessionSnapshot.self, from: bytes) }
        }
        var hidden = pairs
        hidden[1] = ["applied": ["unknownHistory": "must not be discarded"]]
        jsonState["commandResultsByID"] = hidden; object["state"] = jsonState
        let hiddenBytes = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: (any Error).self) { _ = try M3RetentionPayloadInspection.strictDecode(SessionSnapshot.self, from: hiddenBytes) }
        var changed = pairs
        changed[1] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(SessionCommandResult.rejected(.noActiveIntent)))
        jsonState["commandResultsByID"] = changed; object["state"] = jsonState
        let changedBytes = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: (any Error).self) {
            try M3RetentionPayloadInspection.strictFields(legacyOrder, encoded: changedBytes, session: true)
        }
        jsonState["commandResultsByID"] = pairs + [UUID().uuidString, pairs[1]]; object["state"] = jsonState
        let extraBytes = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: (any Error).self) {
            try M3RetentionPayloadInspection.strictFields(legacyOrder, encoded: extraBytes, session: true)
        }
    }

    #if DEBUG
    @Test("Actual fresh bootstrap binds production provenance; Settings cancel is read only")
    func cancel() async throws {
        let f = try ProductionHistoryFixture(); defer { f.remove() }
        let owner = try #require(f.repository.rootAdmission)
        let identity = try #require(try owner.historyCatalogIdentity())
        let registry = try #require(try M3RetentionCopyRegistry.load(at: f.root))
        #expect(registry.version == 2 && registry.catalogID == identity.catalogID)
        #expect(!FileManager.default.fileExists(atPath: f.root.appending(path: ".history-example-owner").path))
        let before = try f.bytes()
        let model = f.app.makeHistorySettingsModel()
        #expect(model.isAvailable)
        await model.openPreview()
        let preview = try #require(model.preview, Comment(rawValue: model.error ?? "missing preview"))
        #expect(preview.context.anchorTimeZoneIdentifier == "America/Vancouver")
        #expect(preview.sampledCutoff == HistoryRetentionLabScenario.cutoff)
        #expect(preview.eligibleCount > 0)
        model.cancel()
        #expect(model.preview == nil && model.result == nil && !model.requiresRecovery)
        #expect(try f.bytes() == before)
    }

    @Test("Stale confirmation resumes the original live actors, including after a previous clear")
    func stale() async throws {
        let f = try ProductionHistoryFixture(); defer { f.remove() }
        for previouslyCleared in [false, true] {
            if previouslyCleared {
                let clear = f.app.makeHistorySettingsModel()
                await clear.openPreview(); await clear.confirm()
                try #require(clear.result != nil, Comment(rawValue: clear.error ?? "no result"))
            }
            let originalActor = try #require(f.app.historyPersistenceForTesting)
            let model = f.app.makeHistorySettingsModel()
            await model.openPreview(); try #require(model.preview != nil)
            var draft = GentleLoopConfigurationDraft(f.app.configuration)
            draft.appearance = draft.appearance == .dark ? .light : .dark
            try await f.app.updateConfiguration(draft.configuration())
            let before = try f.repository.loadSnapshot()
            await model.confirm()
            #expect(!model.requiresRecovery && model.result == nil)
            #expect(model.error?.contains("changed") == true)
            #expect(f.app.historyPersistenceForTesting === originalActor)
            try await originalActor.checkpoint(at: f.reading, timeZoneIdentifier: f.zone.identifier)
            #expect(try f.repository.loadSnapshot().retentionState == before.retentionState)
            #expect(try f.repository.loadSnapshot().actualIntervals == before.actualIntervals)
        }
    }

    @Test("Confirmed clear preserves live data, replaces stale handles, permits ordinary writes and a second producer-backed clear")
    func clearWriteClearRelaunch() async throws {
        let f = try ProductionHistoryFixture(); defer { f.remove() }
        _ = await f.app.send(.startFocus)
        try #require(f.app.sessionState.activeIntent != nil)
        let before = try f.repository.loadSnapshot()
        let oldRepository = f.repository
        let oldSession = try #require(f.app.historyPersistenceForTesting)
        let oldPlans = try #require(f.app.planCommandService)
        let reminder = SelectedDayPlanReminderCoordinator(planService: oldPlans, timeZone: f.zone,
            occurrenceStore: M3SelectedDayPlanReminderOccurrenceStore(repository: oldRepository), clock: { f.reading.wallTime })
        f.app.registerHistoryReminder(reminder)
        let model = f.app.makeHistorySettingsModel()
        await model.openPreview(); let preview = try #require(model.preview)
        await model.confirm()
        try #require(model.result != nil, Comment(rawValue: model.error ?? "no result"))
        let after = try f.repository.loadSnapshot()
        #expect(f.repository !== oldRepository)
        #expect(f.repository.rootAdmission?.stamp.generation == 2)
        #expect(throws: StorageRootAdmissionError.closed) { _ = try oldRepository.loadSnapshot() }
        await #expect(throws: SessionPersistenceCoordinatorError.alreadyShutDown) {
            try await oldSession.checkpoint(at: f.reading, timeZoneIdentifier: f.zone.identifier)
        }
        #expect(throws: (any Error).self) { _ = try oldPlans.load(for: f.tomorrow) }
        #expect(after.actualIntervals == before.actualIntervals.filter {
            !M3HistoryRetention.eligible($0, cutoff: preview.retention.historyClearedBefore)
        })
        #expect(after.plannedOccurrences == before.plannedOccurrences)
        #expect(after.runtime?.configuration == before.runtime?.configuration)
        #expect(after.runtime?.onboarding == before.runtime?.onboarding)
        let priorSession = try JSONDecoder().decode(SessionSnapshot.self, from: #require(before.runtime?.session))
        let nextSession = try JSONDecoder().decode(SessionSnapshot.self, from: #require(after.runtime?.session))
        #expect(nextSession.state.activeIntent == priorSession.state.activeIntent)
        #expect(nextSession.state.pendingScheduleOccurrence == priorSession.state.pendingScheduleOccurrence)
        #expect(nextSession.state.protectionSuppression == priorSession.state.protectionSuppression)
        #expect(nextSession.state.commandResultsByID == priorSession.state.commandResultsByID)
        #expect(nextSession.lastDurableObservation == priorSession.lastDurableObservation)
        #expect(after.deviceIdentities == before.deviceIdentities)
        try reminder.refresh()
        try await f.app.historyPersistenceForTesting?.checkpoint(at: f.reading, timeZoneIdentifier: f.zone.identifier)
        var draft = GentleLoopConfigurationDraft(f.app.configuration); draft.appearance = .dark
        try await f.app.updateConfiguration(draft.configuration())
        try await f.app.saveOnboardingProgress(f.app.onboardingProgress)
        let plans = try #require(f.app.planCommandService)
        let current = try plans.load(for: f.tomorrow)
        let block = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 600, endMinute: 610, note: "post-clear write")
        let saved = try plans.save(blocks: current.blocks + [block], for: f.tomorrow,
                                  expectedRevision: current.revision, within: plans.workday(for: f.tomorrow))
        #expect(saved.blocks.contains(block))
        let owner = try #require(f.repository.rootAdmission)
        let ownership = try M3ProductionHistoryOwnership(admission: owner)
        let copy = try M3RetentionCopyRegistry.createRetiredStore(ownership: ownership,
            admission: owner, snapshot: f.repository.loadSnapshot())
        let copyPath = "gentle-loop-v1.sqlite.pre-v2-\(copy.uuidString).sqlite"
        #expect(FileManager.default.fileExists(atPath: f.root.appending(path: copyPath).path))
        let again = f.app.makeHistorySettingsModel()
        await again.openPreview(); try #require(again.preview != nil, Comment(rawValue: again.error ?? "no second preview"))
        await again.confirm(); try #require(again.result != nil, Comment(rawValue: again.error ?? "no second result"))
        #expect(f.repository.rootAdmission?.stamp.generation == 3)
        #expect(!FileManager.default.fileExists(atPath: f.root.appending(path: copyPath).path))
        let watermark = try f.repository.loadSnapshot().retentionState
        await f.app.prepareForOrderlyShutdown()
        try f.relaunch()
        #expect(try f.repository.loadSnapshot().retentionState == watermark)
        #expect(try f.app.planCommandService?.load(for: f.tomorrow).blocks.contains(block) == true)
        let cli = try LocalPlanCommandEnvironment(dataStoreURL: f.root, now: { f.reading.wallTime }, timeZone: f.zone)
        try cli.close()
    }

    @Test("Clear and interrupted-clear retry keep the saved Workday zone for plan edits and reminder delivery",
          arguments: [false, true])
    func successorScheduleAndReminder(interrupt: Bool) async throws {
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let vancouver = try #require(TimeZone(identifier: "America/Vancouver"))
        let f = try ProductionHistoryFixture(deviceZone: tokyo)
        defer { f.remove() }
        let oldPlans = try #require(f.app.planCommandService)
        let reminder = SelectedDayPlanReminderCoordinator(
            planService: oldPlans, timeZone: f.app.selectedPlanTimeZone,
            occurrenceStore: M3SelectedDayPlanReminderOccurrenceStore(repository: f.repository),
            clock: { f.reading.wallTime }, occurrenceTiming: f.app.selectedPlanOccurrenceTiming)
        f.app.registerHistoryReminder(reminder)
        let model = f.app.makeHistorySettingsModel()
        await model.openPreview()
        let preview = try #require(model.preview, Comment(rawValue: model.error ?? model.unavailableReason))
        #expect(preview.context.anchorTimeZoneIdentifier == vancouver.identifier)
        if interrupt { f.app.historyFaultForTesting = .afterAuthority }
        await model.confirm()
        if interrupt {
            try #require(model.requiresRecovery)
            await model.retryRecovery()
        }
        try #require(model.result != nil, Comment(rawValue: model.error ?? "missing clear result"))
        #expect(throws: (any Error).self) { _ = try oldPlans.load(for: f.tomorrow) }

        let plans = try #require(f.app.planCommandService)
        let focus = SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 640, endMinute: 670, note: "Focus")
        let rest = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 670, endMinute: 700, note: "Rest")
        let current = try plans.load(for: f.tomorrow)
        _ = try plans.save(blocks: [focus, rest], for: f.tomorrow, expectedRevision: current.revision,
                           within: plans.workday(for: f.tomorrow))
        let saved = try #require(f.repository.loadSnapshot().plannedOccurrences.first { $0.occurrenceID == focus.id })
        #expect(saved.anchorTimeZoneIdentifier == vancouver.identifier)
        let expectedFocusStart = try #require(ISO8601DateFormatter().date(from: "2026-09-21T17:40:00Z"))
        #expect(saved.startsAt == expectedFocusStart)
        try reminder.refresh(at: expectedFocusStart.addingTimeInterval(27 * 60))
        #expect(reminder.timeZone == vancouver)
        #expect(reminder.presentation == .headsUp)
        #expect(reminder.transitionIdentifier == "2026-9-21:\(focus.id.uuidString):\(rest.id.uuidString)")

        // Reset installs a different plan service via the factory retained after Clear.
        #expect(await f.app.send(.resetGentleLoop) == [.openOnboarding])
        #expect(f.app.selectedPlanTimeZone == f.zone)
        #expect(reminder.timeZone == f.zone)
        let rebuilt = try #require(f.app.planCommandService)
        #expect(try rebuilt.load(for: f.tomorrow).blocks.isEmpty)
    }

    @Test("A drained file-backed diagnostics actor rebinds while the old one stays inert, and Clear keeps an old access file")
    func auxiliaryWriters() async throws {
        let f = try ProductionHistoryFixture(); defer { f.remove() }
        let owner = try #require(f.repository.rootAdmission)
        let ledgerURL = f.root.appending(path: "entitlement-v1.json")
        let diagnosticsURL = f.root.appending(path: "diagnostics-v1.json")
        let now = f.reading.wallTime
        let oldDiagnostics = LocalDiagnostics(storage: FileLocalDiagnosticsStorage(url: diagnosticsURL, admission: owner), now: { now })
        try FileEntitlementLedgerStore(url: ledgerURL, admission: owner).save(.empty)
        await oldDiagnostics.record(.init(category: .lifecycle, reason: .launchRecovery))
        let ledgerBefore = try Data(contentsOf: ledgerURL), diagnosticsBefore = try Data(contentsOf: diagnosticsURL)
        await oldDiagnostics.stopAndDrain()
        let model = f.app.makeHistorySettingsModel()
        await model.openPreview(); await model.confirm()
        try #require(model.result != nil, Comment(rawValue: model.error ?? "no clear result"))
        #expect(try Data(contentsOf: ledgerURL) == ledgerBefore)
        #expect(try Data(contentsOf: diagnosticsURL) == diagnosticsBefore)
        let diagnostics = await oldDiagnostics.successorAfterHistory(admission: try #require(f.repository.rootAdmission))
        await oldDiagnostics.record(.init(category: .session, reason: .persistenceUnavailable))
        #expect(try Data(contentsOf: diagnosticsURL) == diagnosticsBefore)
        await diagnostics.record(.init(category: .session, reason: .persistenceUnavailable))
        #expect(try Data(contentsOf: ledgerURL) == ledgerBefore)
        #expect(try Data(contentsOf: diagnosticsURL) != diagnosticsBefore)
        await diagnostics.stopAndDrain()
    }

    @Test("Actual CLI attachment refuses copy removal, then the same saved request completes after peer close")
    func realPeerRefusal() async throws {
        let f = try ProductionHistoryFixture(); defer { f.remove() }
        let owner = try #require(f.repository.rootAdmission)
        _ = try M3RetentionCopyRegistry.createRetiredStore(ownership: M3ProductionHistoryOwnership(admission: owner),
            admission: owner, snapshot: f.repository.loadSnapshot())
        let peer = try LocalPlanCommandEnvironment(dataStoreURL: f.root, now: { f.reading.wallTime }, timeZone: f.zone)
        defer { try? peer.close() }
        let model = f.app.makeHistorySettingsModel()
        await model.openPreview(); let request = try #require(model.preview)
        await model.confirm()
        #expect(model.result == nil && model.requiresRecovery)
        try peer.close()
        await model.retryRecovery()
        try #require(model.result != nil, Comment(rawValue: model.error ?? "no peer retry result"))
        #expect(f.repository.rootAdmission?.completedHistory?.binding.operationID == request.id)
    }

    @Test("Real Settings keeps interrupted work fenced; retry or ordinary bootstrap replays the same request",
          arguments: [M3HistoryRetention.Fault.afterPending, .manifestWriteFailure, .afterManifest,
                      .duringAuthority, .resultJournalWriteFailure, .afterAuthority, .beforeBackup,
                      .afterBackup, .beforeCompleted, .beforeReady])
    func recovery(fault: M3HistoryRetention.Fault) async throws {
        for relaunch in [false, true] {
            let f = try ProductionHistoryFixture(); defer { f.remove() }
            let before = try f.repository.loadSnapshot()
            let model = f.app.makeHistorySettingsModel()
            await model.openPreview(); let request = try #require(model.preview)
            f.app.historyFaultForTesting = fault
            await model.confirm()
            try #require(model.requiresRecovery, Comment(rawValue: model.error ?? "no pending"))
            #expect(model.result == nil)
            #expect(throws: (any Error).self) {
                _ = try LocalPlanCommandEnvironment(dataStoreURL: f.root, now: { f.reading.wallTime }, timeZone: f.zone)
            }
            var draft = GentleLoopConfigurationDraft(f.app.configuration); draft.appearance = .dark
            await #expect(throws: (any Error).self) { try await f.app.updateConfiguration(draft.configuration()) }
            if relaunch {
                await f.app.prepareForOrderlyShutdown()
                try f.relaunch()
            } else {
                await model.retryRecovery()
                try #require(!model.requiresRecovery, Comment(rawValue: model.error ?? "retry pending"))
            }
            let owner = try #require(f.repository.rootAdmission)
            let after = try f.repository.loadSnapshot()
            if fault == .afterPending || fault == .manifestWriteFailure {
                #expect(owner.abortedHistoryOperationID == request.id)
                #expect(after.retentionState == before.retentionState)
                if !relaunch { #expect(model.result == nil) }
            } else {
                #expect(owner.completedHistory?.binding.operationID == request.id)
                #expect(after.retentionState?.historyClearedBefore == request.retention.historyClearedBefore)
                #expect(after.actualIntervals.allSatisfy { !M3HistoryRetention.eligible($0, cutoff: request.retention.historyClearedBefore) })
                if !relaunch { #expect(model.result != nil) }
            }
            try await f.app.historyPersistenceForTesting?.checkpoint(at: f.reading, timeZoneIdentifier: f.zone.identifier)
            try await f.app.updateConfiguration(draft.configuration())
        }
    }

    @Test("Legacy ordinary use stays available without inferred Clear History ownership")
    func legacyUnavailable() async throws {
        let f = try ProductionHistoryFixture(provenance: false); defer { f.remove() }
        #expect(f.repository.rootAdmission == nil)
        let model = f.app.makeHistorySettingsModel()
        #expect(!model.isAvailable && model.unavailableReason.contains("upgrade path"))
        var draft = GentleLoopConfigurationDraft(f.app.configuration); draft.appearance = .dark
        try await f.app.updateConfiguration(draft.configuration())
        await f.app.prepareForOrderlyShutdown()
        try f.relaunch()
        #expect(f.app.configuration.appearance == .dark)
    }

    @Test("Missing or corrupt canonical authority never falls back to the sanitized backup", arguments: [false, true])
    func noUnprovedAdoption(missing: Bool) async throws {
        let f = try ProductionHistoryFixture(); defer { f.remove() }
        let model = f.app.makeHistorySettingsModel()
        await model.openPreview(); await model.confirm()
        try #require(model.result != nil)
        var draft = GentleLoopConfigurationDraft(f.app.configuration); draft.appearance = .dark
        try await f.app.updateConfiguration(draft.configuration()) // Newer evidence than the backup.
        await f.app.prepareForOrderlyShutdown()
        let path = f.root.appending(path: M3DataBootstrap.storeFilename)
        if missing { try FileManager.default.removeItem(at: path) }
        else { try Data("corrupt canonical with newer state".utf8).write(to: path) }
        let before = try f.bytes()
        #expect(throws: (any Error).self) { try f.relaunch() }
        #expect(try f.bytes() == before)
    }

    @Test("Unsupported provenance and unknown inputs refuse without deleting evidence")
    func refusal() async throws {
        let f = try ProductionHistoryFixture(); defer { f.remove() }
        for filename in ["unknown-history.json", ".history-example-owner"] {
            let path = f.root.appending(path: filename), bytes = Data("not registered".utf8)
            try bytes.write(to: path)
            let before = try f.repository.loadSnapshot()
            let model = f.app.makeHistorySettingsModel()
            await model.openPreview()
            #expect(model.preview == nil && model.result == nil)
            #expect(try Data(contentsOf: path) == bytes)
            #expect(try f.repository.loadSnapshot() == before)
            try FileManager.default.removeItem(at: path)
        }
    }
    #endif
}

#if DEBUG
@MainActor
private final class HistoryMaintenanceHold {
    private var suspended = false
    private var suspendedWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var queuedCount = 0
    private var wantedCount = 0
    private var queuedWaiter: CheckedContinuation<Void, Never>?
    func suspend() async {
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
            suspended = true; suspendedWaiter?.resume(); suspendedWaiter = nil
        }
    }
    func waitForSuspension() async {
        if suspended { return }
        await withCheckedContinuation { suspendedWaiter = $0 }
    }
    func queued() {
        queuedCount += 1
        if queuedCount >= wantedCount { queuedWaiter?.resume(); queuedWaiter = nil }
    }
    func waitForQueued(_ count: Int) async {
        wantedCount = count
        if queuedCount >= count { return }
        await withCheckedContinuation { queuedWaiter = $0 }
    }
    func release() { releaseWaiter?.resume(); releaseWaiter = nil }
}

/// Synthetic typed data is installed only in this test's absent temporary root.
/// Ownership always comes from the ordinary live bootstrap, never a Lab owner.
@MainActor
private final class ProductionHistoryFixture {
    private final class Clock {
        var reading: ClockReading
        init(_ reading: ClockReading) { self.reading = reading }
    }
    let root: URL
    let zone: TimeZone
    private let clock: Clock
    var reading: ClockReading { clock.reading }
    let tomorrow = SelectedDayPlanDate(year: 2026, month: 9, day: 21)
    var app: GentleLoopAppStore
    var repository: CoreDataM3DataRepository { app.historyRepositoryForTesting! }

    init(provenance: Bool = true, parent: URL = FileManager.default.temporaryDirectory,
         deviceZone: TimeZone = TimeZone(identifier: "America/Vancouver")!) throws {
        zone = deviceZone
        root = parent.appending(path: "gl-production-history-\(UUID().uuidString)")
        let sample = try HistoryRetentionLabScenario.sample()
        let session = try JSONDecoder().decode(SessionSnapshot.self, from: sample.runtime!.session!)
        clock = Clock(session.lastDurableObservation)
        let clock = clock
        if !provenance { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        let first = try AppBootstrap.make(configuration: .live, liveClock: { clock.reading }, liveTimeZone: zone,
            liveDataStoreURL: root, liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(), makeID: UUID.init)
        app = first.store
        let repository = first.store.historyRepositoryForTesting!
        var configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: sample.runtime!.configuration)
        configuration.workdayCalendar = WorkdayCalendar(anchorTimeZoneIdentifier: "America/Vancouver",
                                                         baselineRules: configuration.workdayRules)
        let progress = OnboardingProgress.completed(configuration: configuration, launchAtLoginEnabled: false)
        try repository.install(M3DataSnapshot(plannedOccurrences: sample.plannedOccurrences,
            actualIntervals: sample.actualIntervals,
            runtime: M3RuntimeState(deviceID: sample.runtime!.deviceID,
                configuration: JSONEncoder().encode(configuration), session: sample.runtime!.session,
                onboarding: JSONEncoder().encode(progress), activeExecutionID: sample.runtime!.activeExecutionID),
            quarantine: sample.quarantine, planDocuments: sample.planDocuments,
            deviceIdentities: sample.deviceIdentities))
        try repository.shutdown(); try repository.rootAdmission?.close()
        try relaunch()
    }

    func relaunch() throws {
        let clock = clock
        app = try AppBootstrap.make(configuration: .live, liveClock: { clock.reading }, liveTimeZone: zone,
            liveDataStoreURL: root, liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(), makeID: UUID.init).store
    }
    func advanceClock(by seconds: TimeInterval) {
        clock.reading = ClockReading(wallTime: reading.wallTime.addingTimeInterval(seconds),
            continuousTime: ContinuousClockReading(scopeID: reading.continuousTime.scopeID,
                seconds: reading.continuousTime.seconds + seconds))
    }
    func remove() {
        app.stopRuntime()
        try? repository.shutdown(); try? repository.rootAdmission?.close()
        try? FileManager.default.removeItem(at: root)
    }
    func bytes() throws -> [String: Data] {
        let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])!
        var result: [String: Data] = [:]
        for case let url as URL in entries where try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            result[String(url.path.dropFirst(root.path.count))] = try Data(contentsOf: url)
        }
        return result
    }
}
#endif
