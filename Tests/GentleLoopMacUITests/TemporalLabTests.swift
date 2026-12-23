#if DEBUG
import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Temporal Lab foundation") @MainActor
struct TemporalLabTests {
    @Test("persistent navigation keeps isolated fixtures mounted and the toolbar clock scoped")
    func navigationPreservesPanelSessionsAndPrimaryState() throws {
        let fixture = try LabFixture()
        defer { fixture.remove() }
        let primary = try fixture.session()
        try primary.loadFoundationSample()
        let primarySnapshot = primary.snapshot
        let primaryClock = primary.clock.capture()

        let autoStart = try M3AutoStartLabSession.openIsolated()
        let transition = try M3AutoStartLabSession.openTransitionScenario(
            configuration: M3TransitionLabConfiguration(firstKind: .focus, secondKind: .focus, gap: .long)
        )
        let sessions = TemporalLabCompatibilitySessionOwner(
            autoStartSession: autoStart,
            transitionSession: transition
        )
        defer { sessions.close() }
        let autoStartRoot = URL(fileURLWithPath: autoStart.storePath).deletingLastPathComponent()
        let transitionRoot = URL(fileURLWithPath: transition.storePath).deletingLastPathComponent()
        let autoStartClock = autoStart.clock.capture()
        let transitionClock = transition.clock.capture()

        #expect(TemporalLabNavigationTarget.allCases.map(\.clockScope) ==
                Array(repeating: .primaryLab, count: TemporalLabNavigationTarget.allCases.count))
        #expect(TemporalLabClockScope.autoStart != .primaryLab)
        #expect(TemporalLabClockScope.transition != .primaryLab)

        var navigation = TemporalLabNavigationState()
        for target in TemporalLabNavigationTarget.allCases {
            #expect(target.anchorID.hasPrefix("temporal-lab.anchor."))
            #expect(target.accessibilityIdentifier.hasPrefix("temporal-lab.nav."))
            navigation.select(target)
        }

        #expect(navigation.selection == .otherLabsAndTools)
        #expect(sessions.autoStartSession === autoStart)
        #expect(sessions.transitionSession === transition)
        #expect(FileManager.default.fileExists(atPath: autoStartRoot.path))
        #expect(FileManager.default.fileExists(atPath: transitionRoot.path))
        #expect(autoStart.clock.capture() == autoStartClock)
        #expect(transition.clock.capture() == transitionClock)
        #expect(primary.clock.capture() == primaryClock)
        #expect(primary.snapshot == primarySnapshot)

        let history = TemporalLabLayoutData.executionHistory(from: primary.snapshot)
        #expect(history.map(\.executionID) == primary.snapshot.actualIntervals
            .sorted {
                if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
                return $0.executionID.uuidString < $1.executionID.uuidString
            }
            .map(\.executionID))
        #expect(TemporalLabLayoutData.currentActual(in: primary.snapshot,
                                                    at: primary.clock.read().wallTime)?.executionID ==
                primary.snapshot.actualIntervals.first?.executionID)
        #expect(primary.snapshot == primarySnapshot, "Reading the dock must not write execution history")
    }

    @Test("dock resizing preserves a workspace minimum and remains adjustable without dragging")
    func dockResizeBounds() {
        for diagnosticsExpanded in [false, true] {
            let availableHeight: CGFloat = 400
            let minimum = TemporalLabDockLayout.minimumHeight(diagnosticsExpanded: diagnosticsExpanded)
            let maximum = TemporalLabDockLayout.maximumAllowedHeight(
                availableHeight: availableHeight,
                diagnosticsExpanded: diagnosticsExpanded
            )
            let reduced = TemporalLabDockLayout.adjustedHeight(
                minimum + 1,
                by: -10_000,
                availableHeight: availableHeight,
                diagnosticsExpanded: diagnosticsExpanded
            )
            let enlarged = TemporalLabDockLayout.adjustedHeight(
                minimum,
                by: 10_000,
                availableHeight: availableHeight,
                diagnosticsExpanded: diagnosticsExpanded
            )
            let draggedUp = TemporalLabDockLayout.draggedHeight(
                minimum,
                verticalTranslation: -TemporalLabDockLayout.adjustmentStep,
                availableHeight: availableHeight,
                diagnosticsExpanded: diagnosticsExpanded
            )

            #expect(reduced == minimum)
            #expect(enlarged == maximum)
            #expect(draggedUp == TemporalLabDockLayout.adjustedHeight(
                minimum,
                by: TemporalLabDockLayout.adjustmentStep,
                availableHeight: availableHeight,
                diagnosticsExpanded: diagnosticsExpanded
            ))
            #expect(availableHeight - enlarged - TemporalLabDockLayout.splitterHeight
                    >= TemporalLabDockLayout.minimumWorkspaceHeight)
        }

        let smallDiagnostics = TemporalLabDockLayout.diagnosticsViewportHeight(
            availableContentHeight: 140,
            historyViewportHeight: 36,
            hasHistory: true
        )
        let largeDiagnostics = TemporalLabDockLayout.diagnosticsViewportHeight(
            availableContentHeight: 300,
            historyViewportHeight: 84,
            hasHistory: true
        )
        #expect(largeDiagnostics > smallDiagnostics)
    }

    @Test("operational errors take display priority while scenario name validation recovers")
    func scenarioNameFeedbackSurvivesPeriodicRefresh() throws {
        let fixture = try LabFixture()
        defer { fixture.remove() }
        let session = try fixture.session()
        try session.loadAskFirstScenario()
        session.clock.setPaused(false)

        var feedback = TemporalLabActionFeedbackState()
        #expect(throws: TemporalLabStorageError.self) {
            try session.saveScenario(named: " \n\t ")
        }
        feedback.recordInvalidScenarioName()
        #expect(feedback.scenarioNameError == TemporalLabActionFeedbackState.invalidScenarioNameMessage)

        // This is the successful action the running A08 TimelineView performs
        // on each clock refresh. Its transient error reset must leave the
        // scenario-name validation visible.
        do {
            _ = try session.advanceAskFirstAtCurrentTime()
            feedback.actionSucceeded()
        } catch {
            feedback.recordFailure(error)
        }
        #expect(feedback.error == nil)
        #expect(feedback.scenarioNameError == TemporalLabActionFeedbackState.invalidScenarioNameMessage)

        feedback.recordFailure(M3RuntimeActionServiceError.invalidAction)
        let operationalError = try #require(feedback.error)
        #expect(feedback.presentation == .operationalError(operationalError))
        #expect(feedback.scenarioNameError == TemporalLabActionFeedbackState.invalidScenarioNameMessage)

        feedback.actionSucceeded()
        #expect(feedback.error == nil)
        #expect(feedback.presentation == .scenarioNameValidation(
            TemporalLabActionFeedbackState.invalidScenarioNameMessage
        ))

        let tooLong = String(repeating: "9", count: 81)
        feedback.scenarioNameDidChange(to: tooLong)
        #expect(feedback.scenarioNameError == TemporalLabActionFeedbackState.invalidScenarioNameMessage)
        #expect(throws: TemporalLabStorageError.self) {
            try session.saveScenario(named: "  \(tooLong)  ")
        }

        feedback.scenarioNameDidChange(to: "  Recovered experiment  ")
        #expect(feedback.scenarioNameError == nil)
        try session.saveScenario(named: "  Recovered experiment  ")
        feedback.scenarioSaveSucceeded(message: "Saved.")
        #expect(feedback.message == "Saved.")
        #expect(feedback.presentation == .successMessage("Saved."))
        #expect(session.scenarios.map(\.name).contains("Recovered experiment"))
    }

    @Test("current Actual state honors the active execution start and end at virtual time")
    func currentActualRespectsIntervalBounds() throws {
        let fixture = try LabFixture()
        defer { fixture.remove() }
        let session = try fixture.session()
        try session.loadRuntimeExecutionSample()
        let focus = try #require(session.snapshot.plannedOccurrences.first { $0.kind == .focus })
        let action = try session.prepareRuntimeAction(.manualSwitch(
            target: .focus,
            plannedOccurrenceID: focus.occurrenceID
        ))
        _ = try session.applyRuntimeAction(action)

        let active = try #require(session.snapshot.actualIntervals.first)
        let endsAt = active.startedAt.addingTimeInterval(60)
        let bounded = M3ActualInterval(
            executionID: active.executionID,
            kind: active.kind,
            startedAt: active.startedAt,
            endedAt: endsAt,
            plannedOccurrenceID: active.plannedOccurrenceID,
            provenanceKind: active.provenanceKind,
            provenancePayload: active.provenancePayload,
            reasonCode: active.reasonCode,
            evidencePayload: active.evidencePayload,
            workdaySnapshot: active.workdaySnapshot
        )
        let intervals = [bounded]
        let activeID = session.snapshot.runtime?.activeExecutionID

        #expect(TemporalLabLayoutData.currentActual(
            in: intervals, activeExecutionID: activeID, at: active.startedAt.addingTimeInterval(-1)
        ) == nil)
        #expect(TemporalLabLayoutData.currentActual(
            in: intervals, activeExecutionID: activeID, at: active.startedAt
        )?.executionID == active.executionID)
        #expect(TemporalLabLayoutData.currentActual(
            in: intervals, activeExecutionID: activeID, at: endsAt.addingTimeInterval(-1)
        )?.executionID == active.executionID)
        #expect(TemporalLabLayoutData.currentActual(
            in: intervals, activeExecutionID: activeID, at: endsAt
        ) == nil)
    }

    @Test("A06 sample reuses production editing, persists midnight and preserves unrelated stores")
    func scheduleInspectorScenario() throws {
        let fixture = try LabFixture()
        let sentinel = try LabFixture()
        defer { fixture.remove(); sentinel.remove() }
        let unrelated = try sentinel.session()
        try unrelated.loadFoundationSample()
        let sentinelFiles = try sentinel.fileContents()
        let session = try fixture.session()
        let emptyGeneration = session.repositoryGeneration
        try session.loadScheduleInspectorSample()
        #expect(session.repositoryGeneration != emptyGeneration)
        let sampleGeneration = session.repositoryGeneration
        let service = try session.makeScheduleInspectorService()
        let zone = TemporalLabScheduleInspectorSample.zone
        let now = session.scheduleInspectorNow()
        let week = try CurrentWeekScheduleState.load(service: service, now: now, timeZone: zone)
        let today = week.days[2]
        let bound = try #require(today.plan.blocks.first { $0.id == TemporalLabScheduleInspectorSample.boundID })
        #expect(ScheduleBlockInspector.edit(service: service, day: today, block: bound, timeZone: zone, now: now) == nil)
        let friday = week.days[4]
        #expect(friday.workday.endMinute == 1_440)
        let draft = try #require(ScheduleBlockInspector.create(service: service, day: friday, at: 1_410, timeZone: zone, now: now))
        draft.draft.kind = .rest
        #expect(draft.save())
        try session.refreshStoredSnapshot()
        #expect(session.runtimeInspector == nil)
        #expect(session.repositoryGeneration == sampleGeneration, "An editor save preserves calendar identity and scroll")
        let saved = session.snapshot
        #expect(saved.actualIntervals.count == 1)
        try session.saveScenario(named: "A06 midnight saved")
        let scenarioID = try #require(session.scenarios.last?.id)
        let reopened = try fixture.session()
        let reopenGeneration = reopened.repositoryGeneration
        try reopened.loadScenario(id: scenarioID)
        #expect(reopened.repositoryGeneration != reopenGeneration)
        #expect(reopened.snapshot == saved)
        let reopenedService = try reopened.makeScheduleInspectorService()
        #expect(try reopenedService.load(for: friday.id).blocks.contains { $0.id == draft.draft.id && $0.endMinute == 1_440 })
        let restoreGeneration = reopened.repositoryGeneration
        let restoreTime = reopened.scheduleInspectorNow()
        try reopened.loadScenario(id: scenarioID)
        #expect(reopened.scheduleInspectorNow() == restoreTime)
        #expect(reopened.repositoryGeneration != restoreGeneration, "Same-clock scenario replacement still invalidates the old editor/page")
        let beforeClear = reopened.repositoryGeneration
        try reopened.clearLabData()
        #expect(reopened.repositoryGeneration != beforeClear)
        #expect(reopened.snapshot.runtime == nil)
        #expect(try sentinel.fileContents() == sentinelFiles)
    }

    @Test("A03 projection failures remain visible during snapshot refresh")
    func refreshSurfacesA03ProjectionFailure() throws {
        let fixture = try LabFixture()
        defer { fixture.remove() }
        let session = try fixture.session()
        try session.loadRuntimeContractSample()
        let base = session.snapshot
        let runtime = try #require(base.runtime)
        let initial = try #require(base.actualIntervals.first)
        let admission = try M3RuntimeActionService.a03Admission(base)
        let repository = try CoreDataM3DataRepository.open(storeURL: fixture.storage.repositoryURL)
        defer { try? repository.shutdown() }
        let overrun = M3ActualInterval(
            executionID: initial.executionID,
            kind: initial.kind,
            startedAt: initial.startedAt,
            endedAt: admission.coverage.endAt.addingTimeInterval(1),
            plannedOccurrenceID: initial.plannedOccurrenceID,
            provenanceKind: initial.provenanceKind,
            provenancePayload: initial.provenancePayload,
            reasonCode: initial.reasonCode,
            evidencePayload: initial.evidencePayload,
            workdaySnapshot: initial.workdaySnapshot
        )
        let invalid = M3DataSnapshot(
            plannedOccurrences: base.plannedOccurrences,
            actualIntervals: [overrun],
            runtime: M3RuntimeState(
                deviceID: runtime.deviceID,
                configuration: runtime.configuration,
                session: runtime.session,
                onboarding: runtime.onboarding,
                activeExecutionID: nil,
                sessionRevision: runtime.sessionRevision
            ),
            quarantine: base.quarantine,
            planDocuments: base.planDocuments,
            reminderDocuments: base.reminderDocuments,
            actionReceipts: base.actionReceipts,
            lifecycleIntervals: base.lifecycleIntervals,
            actionEvents: base.actionEvents,
            deviceIdentities: base.deviceIdentities,
            retentionState: base.retentionState,
            planProposals: base.planProposals
        )
        try repository.install(invalid)
        session.clock.jump(to: admission.coverage.endAt)
        #expect(throws: M3RuntimeActionServiceError.invalidProjection) {
            try session.refreshStoredSnapshot()
        }
    }

    @Test("minute-precision UTC Jump reaches the exact tracking end")
    func minutePrecisionJumpReachesTrackingEnd() throws {
        let fixture = try LabFixture()
        defer { fixture.remove() }
        let session = try fixture.session()
        try session.loadRuntimeContractSample()
        let admission = try M3RuntimeActionService.a03Admission(session.snapshot)
        let coverage = admission.coverage

        let temporaryFocus = try session.prepareRuntimeAction(
            .manualSwitch(target: .focus, plannedOccurrenceID: nil)
        )
        _ = try session.applyRuntimeAction(temporaryFocus)
        #expect(session.runtimeInspector?.projection == .tracked(.focus))

        // The UTC DatePicker shows only hour and minute but retains this hidden
        // second and fraction from the initial 09:00:01 value.
        let selected = coverage.endAt.addingTimeInterval(1.375)
        session.clock.jump(toMinutePrecision: selected)
        let jumped = session.clock.read().wallTime
        #expect(session.clock.isPaused)
        #expect(jumped == coverage.endAt)

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let displayed = utc.dateComponents(
            [.year, .month, .day, .hour, .minute, .second, .nanosecond],
            from: jumped
        )
        #expect(displayed.year == 2026)
        #expect(displayed.month == 9)
        #expect(displayed.day == 14)
        #expect(displayed.hour == 17)
        #expect(displayed.minute == 0)
        #expect(displayed.second == 0)
        #expect(displayed.nanosecond == 0)

        let endAction = try session.prepareRuntimeAction(.leaveTracking)
        #expect(endAction.transition.at == coverage.endAt)
        _ = try session.applyRuntimeAction(endAction)
        #expect(session.runtimeInspector?.projection == .notTracked)
        #expect(session.runtimeInspector?.currentState == nil)
        #expect(session.snapshot.runtime?.activeExecutionID == nil)
        #expect(session.snapshot.actualIntervals.last?.endedAt == coverage.endAt)
    }

    @Test("clock pause, steps and all speeds use injected elapsed time")
    func clockMath() {
        let source = LabTimeSource()
        let clock = TemporalLabClock(source: source.read)
        clock.setPaused(true)
        source.advance(10)
        #expect(clock.read().wallTime == source.origin)
        for seconds in [1.0, 60.0, 300.0] { clock.step(seconds: seconds) }
        #expect(clock.read().wallTime == source.origin.addingTimeInterval(361))
        #expect(clock.read().continuousTime.seconds == 361)
        #expect(clock.isPaused)
        for speed in TemporalLabClock.Speed.allCases {
            clock.setSpeed(speed)
            #expect(clock.isPaused)
            clock.setPaused(false)
            let before = clock.read()
            source.advance(2)
            #expect(clock.read().wallTime.timeIntervalSince(before.wallTime) == Double(speed.rawValue) * 2)
            #expect(clock.read().continuousTime.seconds - before.continuousTime.seconds == Double(speed.rawValue) * 2)
            clock.setPaused(true)
        }
        let elapsed = clock.read().continuousTime.seconds
        clock.jump(to: source.origin.addingTimeInterval(-3_600))
        #expect(clock.read().continuousTime.seconds == elapsed)
        #expect(clock.read().wallTime == source.origin.addingTimeInterval(-3_600))
        clock.step(seconds: -.infinity)
        clock.jump(to: Date(timeIntervalSince1970: .nan))
        #expect(clock.read().continuousTime.seconds == elapsed)
    }

    @Test("Return follows Mac time at 1x and starts a fresh continuous scope")
    func returnToRealTime() {
        let source = LabTimeSource()
        let clock = TemporalLabClock(source: source.read)
        clock.setSpeed(.fastest)
        source.advance(10)
        clock.step(seconds: 300)
        let oldScope = clock.read().continuousTime.scopeID
        clock.returnToRealTime()
        #expect(clock.read().wallTime == source.read().wallTime)
        #expect(clock.speed == .normal)
        #expect(!clock.isPaused)
        #expect(clock.read().continuousTime.scopeID != oldScope)
        source.wallOffset += 3_600
        source.advance(5)
        #expect(clock.read().wallTime == source.read().wallTime)
        #expect(clock.read().continuousTime.seconds == 5)
    }

    @Test("sample persists; scenario restores exact data, clock, speed and pause state")
    func scenarioRoundTrip() throws {
        let fixture = try LabFixture()
        defer { fixture.remove() }
        let session = try fixture.session()
        try session.loadFoundationSample()
        let expected = session.snapshot
        #expect(expected.plannedOccurrences.count == 2)
        #expect(expected.actualIntervals.count == 1)
        #expect(expected.runtime?.deviceID == session.identity)
        #expect(session.clock.read().wallTime == TemporalLabFoundationSample.start.addingTimeInterval(600))
        session.clock.setSpeed(.fast)
        session.clock.step(seconds: 60)
        let time = session.clock.capture()
        try session.saveScenario(named: "  Boundary experiment  ")
        #expect(session.scenarios.first?.name == "Boundary experiment")
        let scenarioID = try #require(session.scenarios.first?.id)
        let identity = session.identity
        session.jumpToNextBoundary()
        #expect(session.clock.read().wallTime == expected.plannedOccurrences[0].endsAt)
        #expect(session.snapshot == expected)
        let timeline = try #require(session.plannedTimeline(at: session.clock.read().wallTime))
        #expect(timeline.observationBoundary == expected.plannedOccurrences[0].endsAt)
        #expect(timeline.segments(in: .observed).isEmpty)
        session.returnToRealTime()
        #expect(session.snapshot == expected)
        #expect(session.scenarios.count == 1)

        // A second repository instance models closing/reopening the Lab.
        let reopened = try fixture.session()
        #expect(reopened.identity == identity)
        #expect(reopened.snapshot == expected)
        #expect(reopened.scenarios.count == 1)
        try reopened.loadScenario(id: scenarioID)
        #expect(reopened.clock.capture() == time)
        #expect(reopened.snapshot == expected)
        #expect(reopened.clock.isPaused)
    }

    @Test("planned blocks keep their authored identity and bounds as only the time boundary advances")
    func plannedTimelineKeepsOccurrencesWhole() throws {
        let fixture = try LabFixture()
        defer { fixture.remove() }
        _ = try fixture.session()
        let start = TemporalLabFoundationSample.start
        let plans = [
            M3PlannedOccurrence(occurrenceID: UUID(), dateKey: "2026-09-14", planRevision: 1,
                                kind: .focus, startsAt: start, endsAt: start.addingTimeInterval(600),
                                anchorTimeZoneIdentifier: "GMT"),
            M3PlannedOccurrence(occurrenceID: UUID(), dateKey: "2026-09-14", planRevision: 1,
                                kind: .focus, startsAt: start.addingTimeInterval(600),
                                endsAt: start.addingTimeInterval(1_200), anchorTimeZoneIdentifier: "GMT"),
            M3PlannedOccurrence(occurrenceID: UUID(), dateKey: "2026-09-14", planRevision: 1,
                                kind: .rest, startsAt: start.addingTimeInterval(1_200),
                                endsAt: start.addingTimeInterval(1_500), anchorTimeZoneIdentifier: "GMT"),
        ]
        let snapshot = M3DataSnapshot(plannedOccurrences: plans, actualIntervals: [], runtime: nil, quarantine: [])
        let session = try TemporalLabSession(storage: fixture.storage,
                                            repository: FailingLabRepository(snapshot: snapshot),
                                            clock: TemporalLabClock(source: LabTimeSource().read))
        let cases: [(seconds: Double, focus: Double, rest: Double, upcoming: Int)] = [
            (-60, 0, 0, 3), (0, 0, 0, 2), (300, 300, 0, 2),
            (600, 600, 0, 1), (900, 900, 0, 1), (1_200, 1_200, 0, 0),
            (1_350, 1_200, 150, 0), (1_500, 1_200, 300, 0), (1_560, 1_200, 300, 0),
        ]
        for sample in cases {
            let date = start.addingTimeInterval(sample.seconds)
            let timeline = try #require(session.plannedTimeline(at: date))
            let segments = timeline.segments(in: .planned)
            #expect(segments.map(\.id) == plans.map { $0.occurrenceID.uuidString })
            #expect(segments.map(\.start) == plans.map(\.startsAt))
            #expect(segments.map(\.end) == plans.map(\.endsAt))
            #expect(segments.map(\.category) == [.plannedFocus, .plannedFocus, .plannedRest])
            #expect(segments.map(TodayTimelinePresentation.segmentLabel) == ["Focus", "Focus", "Rest"])
            #expect(timeline.observationBoundary == start.addingTimeInterval(min(max(sample.seconds, 0), 1_500)))
            #expect(timeline.elapsedDuration(for: .plannedFocus) == sample.focus)
            #expect(timeline.elapsedDuration(for: .plannedRest) == sample.rest)
            let scheduled = segments.filter { $0.disposition == .scheduled }
            #expect(scheduled.count == sample.upcoming)
            #expect(scheduled.allSatisfy { $0.start > date })
            #expect(timeline.segments(in: .observed).isEmpty)
            #expect(session.snapshot == snapshot)
        }
    }

    @Test("save preserves all repository fields, with repository validation on restore")
    func snapshotEnvelopeRoundTrip() throws {
        let sample = try TemporalLabFoundationSample.make(identity: UUID())
        let restored = try JSONDecoder().decode(
            TemporalLabSnapshot.self,
            from: JSONEncoder().encode(TemporalLabSnapshot(sample))
        ).value
        #expect(restored == sample)
    }

    @Test("Return and Clear touch only the injected Lab store; Clear remains empty on reopen")
    func storeIsolation() throws {
        let lab = try LabFixture()
        let sentinel = try LabFixture()
        defer { lab.remove(); sentinel.remove() }
        let productionStandIn = try sentinel.session()
        try productionStandIn.loadFoundationSample()
        try productionStandIn.saveScenario(named: "Unrelated data")
        let sentinelFiles = try sentinel.fileContents()

        let session = try lab.session()
        try session.loadFoundationSample()
        try session.saveScenario(named: "Clear me")
        #expect(session.identity != productionStandIn.identity)
        session.clock.setSpeed(.fastest)
        session.returnToRealTime()
        #expect(session.scenarios.count == 1)
        try session.clearLabData()
        #expect(session.scenarios.isEmpty)
        #expect(session.snapshot.plannedOccurrences.isEmpty)
        #expect(session.snapshot.actualIntervals.isEmpty)
        #expect(session.snapshot.runtime == nil)
        #expect(session.clock.speed == .normal)
        #expect(!session.clock.isPaused)
        #expect(session.nextBoundary == nil)
        #expect(session.plannedTimeline(at: Date()) == nil)
        #expect(try lab.session().snapshot == session.snapshot)
        #expect(try lab.session().scenarios.isEmpty)
        #expect(try sentinel.fileContents() == sentinelFiles)
    }

    @Test("invalid names and missing scenarios preserve current data")
    func validation() throws {
        let fixture = try LabFixture()
        defer { fixture.remove() }
        let session = try fixture.session()
        try session.loadFoundationSample()
        let snapshot = session.snapshot
        #expect(throws: TemporalLabStorageError.self) { try session.saveScenario(named: " \n ") }
        #expect(throws: TemporalLabStorageError.self) { try session.saveScenario(named: String(repeating: "x", count: 81)) }
        #expect(throws: TemporalLabStorageError.self) { try session.loadScenario(id: UUID()) }
        #expect(session.snapshot == snapshot)
        #expect(session.scenarios.isEmpty)
    }

    @Test("unsafe roots and symlinked storage are rejected before writes")
    func unsafeStorage() throws {
        #expect(throws: TemporalLabStorageError.self) {
            try TemporalLabStorage(root: URL(fileURLWithPath: "/private/tmp/production"))
        }
        #expect(throws: TemporalLabStorageError.self) {
            try TemporalLabStorage(root: LiveDataStoreRoot.defaultURL())
        }
        let fixture = try LabFixture()
        let sentinel = try LabFixture()
        defer { fixture.remove(); sentinel.remove() }
        let path = fixture.storage.root.appending(path: "scenarios-v1.json")
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: sentinel.storage.root)
        #expect(throws: TemporalLabStorageError.self) { try fixture.storage.loadArchive() }
        #expect(throws: TemporalLabStorageError.self) {
            try TemporalLabStorage(root: fixture.storage.root)
        }
        #expect(try sentinel.fileContents().isEmpty)
    }

    @Test("repository write failure leaves saved scenarios and clock unchanged")
    func failedClear() throws {
        let fixture = try LabFixture()
        defer { fixture.remove() }
        let original = try fixture.session()
        try original.loadFoundationSample()
        try original.saveScenario(named: "Keep me")
        let archive = try fixture.fileContents()
        let repository = FailingLabRepository(snapshot: original.snapshot)
        let session = try TemporalLabSession(storage: fixture.storage, repository: repository,
                                            clock: TemporalLabClock(source: LabTimeSource().read))
        session.clock.setPaused(true)
        let clock = session.clock.capture()
        #expect(throws: M3DataRepositoryError.self) { try session.clearLabData() }
        #expect(session.snapshot == original.snapshot)
        #expect(session.scenarios.count == 1)
        #expect(session.clock.capture() == clock)
        #expect(try fixture.fileContents() == archive)
    }

    @Test("Release capability gate ignores hostile Lab and fixture arguments")
    func disabledCapability() throws {
        #expect(try AppLaunchConfiguration.resolve(arguments: [
            "Gentle Loop", "--gl-ui-testing", "--gl-temporal-lab",
            "--gl-time", "2000-01-01T00:00:00Z", "--gl-speed", "60",
            "--gl-temporary-store", "/private/tmp/gentle-loop-hostile-lab",
        ], allowsFixtures: false) == .live)
    }
}

@MainActor private final class LabTimeSource {
    let origin = Date(timeIntervalSince1970: 1_800_000_000)
    let scope = UUID()
    var seconds = 1_000.0
    var wallOffset = 0.0
    func read() -> ClockReading {
        ClockReading(wallTime: origin.addingTimeInterval(seconds - 1_000 + wallOffset),
                     continuousTime: .init(scopeID: scope, seconds: seconds))
    }
    func advance(_ seconds: Double) { self.seconds += seconds }
}

@MainActor private struct LabFixture {
    let storage: TemporalLabStorage
    init() throws {
        storage = try TemporalLabStorage(root: URL(fileURLWithPath:
            "/private/tmp/gentle-loop-temporal-lab-test-\(UUID().uuidString)"))
    }
    func session() throws -> TemporalLabSession {
        try TemporalLabSession(
            storage: storage,
            repository: CoreDataM3DataRepository.open(storeURL: storage.repositoryURL),
            clock: TemporalLabClock(source: LabTimeSource().read)
        )
    }
    func fileContents() throws -> [String: Data] {
        let files = try FileManager.default.contentsOfDirectory(at: storage.root,
                                                               includingPropertiesForKeys: nil)
        return try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }
    func remove() { try? FileManager.default.removeItem(at: storage.root) }
}

private struct FailingLabRepository: M3DataRepository {
    let snapshot: M3DataSnapshot
    func loadSnapshot() throws -> M3DataSnapshot { snapshot }
    func install(_ snapshot: M3DataSnapshot) throws { throw M3DataRepositoryError.storeUnavailable }
    func validate() throws {}
    func transitionActual(_ transition: M3ActualTransition) throws -> M3ActualTransitionResult {
        throw M3DataRepositoryError.storeUnavailable
    }
}
#endif
