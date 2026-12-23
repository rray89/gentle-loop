import AppKit
import Foundation
import SwiftUI
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Onboarding")
struct OnboardingTests {
    @Test("Fresh setup recommends a workweek without starting product work")
    func freshSetupIsSafe() throws {
        let configuration = GentleLoopConfiguration.fresh {
            UUID()
        }

        let progress = OnboardingProgress.fresh(
            configuration: configuration,
            launchAtLoginEnabled: false
        )

        #expect(progress.currentStep == .value)
        #expect(!progress.isCompleted)
        #expect(
            progress.workdays.filter(\.enabled).map(\.weekday)
                == [.monday, .tuesday, .wednesday, .thursday, .friday]
        )
        #expect(
            progress.workdays.allSatisfy {
                $0.startMinute == 9 * 60
                    && $0.endMinute == 20 * 60
            }
        )
        #expect(progress.cadence == .recommended)
        #expect(progress.breakExperience == .recommended)
        #expect(!progress.launchAtLoginEnabled)
        #expect(configuration.workdayRules.allSatisfy { !$0.enabled })
    }

    @Test("A configured workweek is preserved when setup is introduced")
    func existingConfigurationIsPreserved() throws {
        var configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        let saturdayIndex = try #require(
            configuration.workdayRules.firstIndex {
                $0.weekday == .saturday
            }
        )
        let saturday = configuration.workdayRules[saturdayIndex]
        configuration.workdayRules[saturdayIndex] = WorkdayRule(
            id: saturday.id,
            revision: 1,
            weekday: .saturday,
            enabled: true,
            localStartTime: LocalTime(hour: 11, minute: 30),
            localEndTime: LocalTime(hour: 19, minute: 15)
        )

        let progress = OnboardingProgress.fresh(
            configuration: configuration,
            launchAtLoginEnabled: true
        )

        #expect(progress.workdays.filter(\.enabled).map(\.weekday) == [
            .saturday,
        ])
        #expect(
            progress.workdays.first {
                $0.weekday == .saturday
            }?.startMinute == 11 * 60 + 30
        )
        #expect(progress.launchAtLoginEnabled)
    }

    @Test("End Preview and Escape can dismiss an active setup preview")
    @MainActor
    func endPreviewDuringOnboarding() async throws {
        let store = OnboardingStoreFixture().store
        _ = await store.send(.startBreakPreview)
        let preview = try #require(store.breakPresentation())
        #expect(preview.isBreakPreview)
        #expect(preview.remainingSeconds == 60)

        _ = await store.send(.endCurrentPhase)

        #expect(store.breakPresentationIntentID == nil)
        #expect(store.breakPreviewDeadline == nil)
        #expect(store.sessionState.activeIntent == nil)
        #expect(store.sessionState.completedIntents.isEmpty)
        #expect(!store.onboardingProgress.isCompleted)
    }

    #if DEBUG
    @Test("The isolated setup preview closes at its own deadline without a running calendar")
    @MainActor
    func isolatedPreviewExpires() async throws {
        let fixture = OnboardingStoreFixture()
        let store = fixture.store
        _ = await store.send(.startBreakPreview)
        let phaseID = try #require(store.breakPresentationIntentID)

        await IsolatedOnboardingView.waitForPreviewDeadline(phaseID, in: store) { delay in
            #expect(delay == .seconds(60))
        }

        #expect(store.breakPresentationIntentID == nil)
        #expect(store.breakPresentation() == nil)
        #expect(store.sessionState.completedIntents.isEmpty)
    }

    @Test("A cancelled or superseded preview deadline cannot dismiss another preview")
    @MainActor
    func isolatedPreviewRespectsOwnership() async throws {
        let store = OnboardingStoreFixture().store
        _ = await store.send(.startBreakPreview)
        let firstID = try #require(store.breakPresentationIntentID)
        await IsolatedOnboardingView.waitForPreviewDeadline(firstID, in: store) { _ in
            throw CancellationError()
        }
        #expect(store.breakPresentationIntentID == firstID)

        await IsolatedOnboardingView.waitForPreviewDeadline(firstID, in: store) { _ in
            _ = await store.send(.endCurrentPhase)
            _ = await store.send(.startBreakPreview)
        }
        let next = try #require(store.breakPresentation())
        #expect(next.phaseID != firstID)
        #expect(next.isBreakPreview)
    }
    #endif

    @Test("Interrupted setup persists the current step and prior choices")
    func progressRoundTrips() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-onboarding-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let store = FileOnboardingProgressStore(
            url: directory.appending(
                path: "onboarding-v1.json",
                directoryHint: .notDirectory
            )
        )
        var progress = OnboardingProgress.fresh(
            configuration: GentleLoopConfiguration.fresh {
                UUID()
            },
            launchAtLoginEnabled: false
        )
        progress.currentStep = .presentation
        progress.launchAtLoginEnabled = true
        progress.breakExperience = BreakExperienceConfiguration(
            enforcementStyle: .immersive,
            soundEnabled: true,
            displaySelection: .mainDisplay
        )
        progress.workdays[0].startMinute = 8 * 60 + 30

        try store.save(progress)
        let restored = try store.load()

        #expect(restored == progress)
        #expect(restored?.schemaVersion == OnboardingProgress.currentSchemaVersion)
    }

    @Test("A corrupt onboarding primary resumes from last known good progress")
    func corruptProgressUsesBackup() throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-onboarding-backup-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let location = directory.appending(
            path: "onboarding-v1.json",
            directoryHint: .notDirectory
        )
        let store = FileOnboardingProgressStore(url: location)
        var first = OnboardingProgress.fresh(
            configuration: GentleLoopConfiguration.fresh {
                UUID()
            },
            launchAtLoginEnabled: false
        )
        first.currentStep = .workday
        try store.save(first)
        var second = first
        second.currentStep = .cadence
        try store.save(second)
        try Data("not-json".utf8).write(to: location, options: .atomic)

        #expect(try store.load() == first)
    }

    @Test("Onboarding rejects cadence values the settings store cannot save")
    func onboardingCadenceUsesConfigurationBounds() {
        var progress = OnboardingProgress.fresh(
            configuration: GentleLoopConfiguration.fresh {
                UUID()
            },
            launchAtLoginEnabled: false
        )
        progress.cadence = RoutineCadence(
            focusDuration: 301,
            shortRestDuration: 10 * 60,
            longRestDuration: 20 * 60,
            longRestAfterFocusCount: 3,
            headsUpDuration: 30
        )

        #expect(
            throws:
                OnboardingProgressValidationError.invalidCadence
        ) {
            try progress.validate()
        }
    }

    @Test("Completing setup applies staged choices and then releases runtime")
    @MainActor
    func completionAppliesConfiguration() async throws {
        let fixture = OnboardingStoreFixture()
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready
        progress.launchAtLoginEnabled = true
        progress.breakExperience = BreakExperienceConfiguration(
            enforcementStyle: .immersive,
            soundEnabled: true,
            displaySelection: .mainDisplay
        )
        progress.cadence = RoutineCadence(
            focusDuration: 45 * 60,
            shortRestDuration: 10 * 60,
            longRestDuration: 25 * 60,
            longRestAfterFocusCount: 4,
            headsUpDuration: 30
        )

        try await fixture.store.completeOnboarding(progress)

        #expect(fixture.store.onboardingProgress.isCompleted)
        #expect(fixture.store.configuration.routineCadence == progress.cadence)
        #expect(
            fixture.store.configuration.breakExperience
                == progress.breakExperience
        )
        #expect(
            fixture.store.configuration.workdayRules.filter(\.enabled)
                .map(\.weekday)
                == [.monday, .tuesday, .wednesday, .thursday, .friday]
        )
        #expect(fixture.launchAtLogin.isEnabled)
        #expect(fixture.onboardingStore.saved.last?.isCompleted == true)
    }

    @Test("Saving setup progress never writes history")
    @MainActor
    func savingProgressHasNoProductSideEffects() async throws {
        let fixture = OnboardingStoreFixture()
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .launchAtLogin

        try await fixture.store.saveOnboardingProgress(progress)

        #expect(fixture.store.sessionState.completedIntents.isEmpty)
        #expect(fixture.store.sessionState.presenceTransitions.isEmpty)
        #expect(fixture.store.sessionState.activeIntent == nil)
    }

    @Test("A setup draft an earlier build left on its access step continues at Ready")
    func retiredAccessStepOpensReady() throws {
        #expect(!OnboardingStep.allCases.map(\.rawValue).contains("access"))
        let steps = try JSONDecoder().decode(
            [OnboardingStep].self,
            from: Data(#"["access","style"]"#.utf8)
        )
        #expect(steps == [.ready, .style])
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(
                [OnboardingStep].self,
                from: Data(#"["unknown"]"#.utf8)
            )
        }
    }

    @Test("Finished setup that an earlier build suspended for access runs again at launch")
    @MainActor
    func launchLiftsOldAccessSuspension() async throws {
        let configuration = GentleLoopConfiguration.fresh { UUID() }
        let fixture = OnboardingStoreFixture(
            configuration: configuration,
            sessionState: SessionState(
                activeIntent: nil,
                automation: .suspendedForAccess,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            onboardingProgress: .completed(
                configuration: configuration,
                launchAtLoginEnabled: false
            )
        )

        await fixture.store.startRuntime()

        #expect(fixture.store.sessionState.automation == .running)
        _ = await fixture.store.send(.startFocus)
        #expect(fixture.store.sessionState.activeIntent?.kind == .focus)
    }

    @Test("Live bootstrap resumes an interrupted onboarding step")
    @MainActor
    func liveBootstrapResumesProgress() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-onboarding-bootstrap-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let reading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 43_200),
            continuousTime: ContinuousClockReading(
                scopeID: UUID(
                    uuidString:
                        "00000000-0000-0000-0000-0000000000c2"
                )!,
                seconds: 1_000
            )
        )
        let first = try AppBootstrap.make(
            configuration: .live,
            liveClock: { reading },
            liveTimeZone: TimeZone(secondsFromGMT: 0)!,
            liveDataStoreURL: directory,
            liveLaunchAtLoginManager:
                VolatileLaunchAtLoginManager(),
            makeID: UUID.init
        )
        var second: AppBootstrap?
        do {
            #expect(!first.store.onboardingProgress.isCompleted)
            var progress = first.store.onboardingProgress
            progress.currentStep = .style
            progress.breakExperience.enforcementStyle = .immersive
            try await first.store.saveOnboardingProgress(progress)

            first.store.beginOrderlySubmissionDrain()
            await first.store.prepareForOrderlyShutdown()
            let reopened = try AppBootstrap.make(
                configuration: .live,
                liveClock: { reading },
                liveTimeZone: TimeZone(secondsFromGMT: 0)!,
                liveDataStoreURL: directory,
                liveLaunchAtLoginManager:
                    VolatileLaunchAtLoginManager(),
                makeID: UUID.init
            )

            second = reopened
            #expect(reopened.store.onboardingProgress.currentStep == .style)
            #expect(
                reopened.store.onboardingProgress.breakExperience
                    .enforcementStyle == .immersive
            )
            #expect(
                FileManager.default.fileExists(
                    atPath: directory.appending(
                        path: M3DataBootstrap.storeFilename
                    ).path
                )
            )
            #expect(!FileManager.default.fileExists(atPath: directory.appending(
                path: "onboarding-v1.json"
            ).path))
        } catch {
            first.store.beginOrderlySubmissionDrain()
            await first.store.prepareForOrderlyShutdown()
            if let second {
                second.store.beginOrderlySubmissionDrain()
                await second.store.prepareForOrderlyShutdown()
            }
            throw error
        }
        if let second {
            second.store.beginOrderlySubmissionDrain()
            await second.store.prepareForOrderlyShutdown()
        }
    }

    @Test("Launch at login remains editable after onboarding")
    @MainActor
    func launchAtLoginRemainsEditable() throws {
        let fixture = OnboardingStoreFixture()

        try fixture.store.setLaunchAtLoginEnabled(true)
        #expect(fixture.store.launchAtLoginEnabled)
        #expect(fixture.launchAtLogin.isEnabled)

        try fixture.store.setLaunchAtLoginEnabled(false)
        #expect(!fixture.store.launchAtLoginEnabled)
        #expect(!fixture.launchAtLogin.isEnabled)
    }

    @Test("An incomplete setup gates restored automation and main-window routing")
    @MainActor
    func incompleteSetupGatesAutomation() async throws {
        var configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        let thursdayIndex = try #require(
            configuration.workdayRules.firstIndex {
                $0.weekday == .thursday
            }
        )
        let thursday = configuration.workdayRules[thursdayIndex]
        configuration.workdayRules[thursdayIndex] = WorkdayRule(
            id: thursday.id,
            revision: 1,
            weekday: .thursday,
            enabled: true,
            localStartTime: LocalTime(hour: 9, minute: 0),
            localEndTime: LocalTime(hour: 17, minute: 0)
        )
        let fixture = OnboardingStoreFixture(
            configuration: configuration
        )

        await fixture.store.startRuntime()

        #expect(fixture.store.sessionState.activeIntent == nil)
        #expect(
            await fixture.store.send(.openToday)
                == [.openOnboarding]
        )

        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready
        try await fixture.store.completeOnboarding(progress)

        #expect(
            fixture.store.sessionState.activeIntent?.source == .routine
        )
        #expect(
            await fixture.store.send(.openToday) == [.openToday]
        )
    }

    @Test("An incomplete setup suspends a restored production intent")
    @MainActor
    func incompleteSetupSuspendsRestoredIntent() async throws {
        let intent = Intent(
            id: UUID(
                uuidString:
                    "00000000-0000-0000-0000-0000000000d1"
            )!,
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 42_600),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: OnboardingStoreFixture.clockScopeID,
                    seconds: 400
                ),
                plannedDuration: 50 * 60
            )
        )
        let fixture = OnboardingStoreFixture(
            sessionState: SessionState(
                activeIntent: intent,
                automation: .running,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            )
        )
        var staleViewProgress = fixture.store.onboardingProgress

        await fixture.store.startRuntime()

        #expect(fixture.store.sessionState.activeIntent == nil)
        #expect(
            fixture.store.sessionState.automation
                == .suspendedForAccess
        )
        #expect(
            fixture.store.sessionState.completedIntents.last?.intent.id
                == intent.id
        )
        #expect(
            fixture.store.sessionState.completedIntents.last?.reason
                == .accessRestricted
        )

        staleViewProgress.currentStep = .ready
        try await fixture.store.completeOnboarding(staleViewProgress)

        #expect(fixture.store.sessionState.automation == .running)
        #expect(
            fixture.store.sessionState.activeIntent?.source == .routine
        )
    }

    @Test("An incomplete setup does not append production presence")
    @MainActor
    func incompleteSetupDoesNotRecordPresence() async throws {
        let workdayID = UUID(
            uuidString:
                "00000000-0000-0000-0000-0000000000d2"
        )!
        let logicalWorkdayID = UUID(
            uuidString:
                "00000000-0000-0000-0000-0000000000d3"
        )!
        let ruleID = UUID(
            uuidString:
                "00000000-0000-0000-0000-0000000000d4"
        )!
        let initialTransition = PresenceTransition(
            id: UUID(
                uuidString:
                    "00000000-0000-0000-0000-0000000000d5"
            )!,
            workdayInstanceID: workdayID,
            at: Date(timeIntervalSince1970: 42_000),
            bucket: .activeUse
        )
        let fixture = OnboardingStoreFixture(
            sessionState: SessionState(
                activeIntent: nil,
                automation: .suspendedForAccess,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                routineCadenceSequence: 0,
                routineLogicalWorkdayID: logicalWorkdayID,
                workdayInstances: [
                    WorkdayInstance(
                        id: workdayID,
                        logicalWorkdayID: logicalWorkdayID,
                        ruleID: ruleID,
                        ruleRevision: 0,
                        lineageSegment: 0,
                        localDayKey: "1970-01-01",
                        startAt: Date(timeIntervalSince1970: 32_400),
                        endAt: Date(timeIntervalSince1970: 61_200),
                        timeZoneIdentifier: "GMT",
                        utcOffsetAtStart: 0
                    ),
                ],
                currentWorkdayInstanceID: workdayID,
                pendingRoutineRest: nil,
                activeRoutineRest: nil,
                completedRoutineOccurrences: [],
                presenceTransitions: [initialTransition],
                commandResultsByID: [:]
            )
        )

        await fixture.store.startRuntime()
        await fixture.store.synchronizeRuntime()

        #expect(
            fixture.store.sessionState.presenceTransitions
                == [initialTransition]
        )
    }

    @Test("Completing setup preserves a genuine pre-existing pause")
    @MainActor
    func completionPreservesGenuinePause() async throws {
        let fixture = OnboardingStoreFixture(
            sessionState: SessionState(
                activeIntent: nil,
                automation: .paused(until: .indefinitely),
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            )
        )
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready

        // Ready promises no focus that the kept pause would withhold.
        #expect(await fixture.store.onboardingFirstFocus(for: progress) == nil)

        try await fixture.store.completeOnboarding(progress)

        #expect(
            fixture.store.sessionState.automation
                == .paused(until: .indefinitely)
        )
        #expect(fixture.store.sessionState.activeIntent == nil)
    }

    @Test("Inside the chosen workday, Ready promises the focus Finish Setup begins")
    @MainActor
    func readyPromisesFocusInsideWorkday() async throws {
        // Thursday 12:00 UTC, inside the recommended Mon–Fri 9:00–20:00.
        let fixture = OnboardingStoreFixture()
        await fixture.store.startRuntime()
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready

        #expect(
            await fixture.store.onboardingFirstFocus(for: progress) == .atFinish
        )

        try await fixture.store.completeOnboarding(progress)

        #expect(fixture.store.sessionState.automation == .running)
        #expect(
            fixture.store.sessionState.activeIntent?.source == .routine
        )
        #expect(
            fixture.store.sessionState.activeIntent?.kind == .focus
        )
    }

    @Test("Outside the chosen workday, Ready names the start that begins the focus")
    @MainActor
    func readyNamesNextWorkdayStartOutsideWorkday() async throws {
        // Saturday 1970-01-03 12:00 UTC: the recommended workweek next
        // starts on Monday 1970-01-05 at 09:00.
        let fixture = OnboardingStoreFixture(
            wallTime: Date(timeIntervalSince1970: 216_000)
        )
        await fixture.store.startRuntime()
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready

        #expect(
            await fixture.store.onboardingFirstFocus(for: progress)
                == .atWorkdayStart(
                    Date(timeIntervalSince1970: 378_000),
                    timeZoneIdentifier:
                        TimeZone(secondsFromGMT: 0)!.identifier
                )
        )

        try await fixture.store.completeOnboarding(progress)

        #expect(fixture.store.sessionState.automation == .running)
        #expect(fixture.store.sessionState.activeIntent == nil)

        // The named start is when the focus actually begins.
        fixture.clock.advance(to: Date(timeIntervalSince1970: 377_940))
        await fixture.store.synchronizeRuntime()
        #expect(fixture.store.sessionState.activeIntent == nil)
        fixture.clock.advance(to: Date(timeIntervalSince1970: 378_000))
        await fixture.store.synchronizeRuntime()
        #expect(
            fixture.store.sessionState.activeIntent?.source == .routine
        )
        #expect(
            fixture.store.sessionState.activeIntent?.kind == .focus
        )
    }

    @Test("A pause whose time has passed resumes, so Ready promises the focus")
    @MainActor
    func readyTreatsExpiredPauseAsRunning() async throws {
        // Thursday 12:00 UTC; the pause ended at 11:06.
        let fixture = OnboardingStoreFixture(
            configuration: Self.workweek(),
            sessionState: Self.session(
                automation: .paused(
                    until: .date(Date(timeIntervalSince1970: 40_000))
                )
            )
        )
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready

        #expect(
            await fixture.store.onboardingFirstFocus(for: progress) == .atFinish
        )

        try await fixture.store.completeOnboarding(progress)

        #expect(fixture.store.sessionState.automation == .running)
        #expect(
            fixture.store.sessionState.activeIntent?.kind == .focus
        )
    }

    @Test("A pause that has not ended yet is kept, so Ready promises nothing")
    @MainActor
    func readyKeepsUnexpiredPause() async throws {
        let pause = AutomationState.paused(
            until: .date(Date(timeIntervalSince1970: 50_000))
        )
        let fixture = OnboardingStoreFixture(
            configuration: Self.workweek(),
            sessionState: Self.session(automation: pause)
        )
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready

        #expect(await fixture.store.onboardingFirstFocus(for: progress) == nil)

        try await fixture.store.completeOnboarding(progress)

        #expect(fixture.store.sessionState.automation == pause)
        #expect(fixture.store.sessionState.activeIntent == nil)
    }

    @Test("Stop for Today holds today's workday, so Ready names the next start")
    @MainActor
    func readyRespectsStopForToday() async throws {
        let configuration = Self.workweek()
        let now = Date(timeIntervalSince1970: 43_200)
        let window = try #require(
            WorkWindowResolver.match(
                at: now,
                rules: configuration.workdayRules,
                timeZone: TimeZone(secondsFromGMT: 0)!
            )
        )
        let logicalWorkdayID = UUID()
        let instance = WorkdayInstance(
            id: UUID(),
            logicalWorkdayID: logicalWorkdayID,
            match: window
        )
        let fixture = OnboardingStoreFixture(
            configuration: configuration,
            sessionState: Self.session(
                automation: .stoppedForLogicalWorkday(logicalWorkdayID),
                instance: instance
            )
        )
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready

        // Friday 1970-01-02 09:00 UTC.
        #expect(
            await fixture.store.onboardingFirstFocus(for: progress)
                == .atWorkdayStart(
                    Date(timeIntervalSince1970: 118_800),
                    timeZoneIdentifier:
                        TimeZone(secondsFromGMT: 0)!.identifier
                )
        )

        try await fixture.store.completeOnboarding(progress)

        #expect(
            fixture.store.sessionState.automation
                == .stoppedForLogicalWorkday(logicalWorkdayID)
        )
        #expect(fixture.store.sessionState.activeIntent == nil)

        fixture.clock.advance(to: Date(timeIntervalSince1970: 118_800))
        await fixture.store.synchronizeRuntime()
        #expect(fixture.store.sessionState.automation == .running)
        #expect(
            fixture.store.sessionState.activeIntent?.kind == .focus
        )
    }

    @Test("A Stop for Today from an earlier workday has ended, so Ready promises the focus")
    @MainActor
    func readyTreatsEarlierStopAsEnded() async throws {
        let configuration = Self.workweek()
        // Wednesday 1969-12-31 12:00 UTC.
        let window = try #require(
            WorkWindowResolver.match(
                at: Date(timeIntervalSince1970: -43_200),
                rules: configuration.workdayRules,
                timeZone: TimeZone(secondsFromGMT: 0)!
            )
        )
        let logicalWorkdayID = UUID()
        let fixture = OnboardingStoreFixture(
            configuration: configuration,
            sessionState: Self.session(
                automation: .stoppedForLogicalWorkday(logicalWorkdayID),
                instance: WorkdayInstance(
                    id: UUID(),
                    logicalWorkdayID: logicalWorkdayID,
                    match: window
                )
            )
        )
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready

        #expect(
            await fixture.store.onboardingFirstFocus(for: progress) == .atFinish
        )

        try await fixture.store.completeOnboarding(progress)

        #expect(fixture.store.sessionState.automation == .running)
        #expect(
            fixture.store.sessionState.activeIntent?.kind == .focus
        )
    }

    @Test("A Schedule occurrence due now takes the first turn; a later one does not")
    @MainActor
    func readyFollowsScheduleOccurrences() async throws {
        // Thursday 12:00 UTC inside 09:00–17:00.
        func fixture(scheduleAt hour: Int) throws -> OnboardingStoreFixture {
            var configuration = Self.workweek()
            configuration.scheduleRules = [
                ScheduleRule(
                    id: UUID(),
                    revision: 0,
                    kind: .focus,
                    weekdays: [.thursday],
                    localStartTime: LocalTime(hour: hour, minute: 0),
                    duration: 50 * 60,
                    enabled: true,
                    startPolicy: .notify,
                    gracePeriod: 10 * 60,
                    timeZoneMode: .floatingLocal
                ),
            ]
            try configuration.validate()
            return OnboardingStoreFixture(configuration: configuration)
        }

        // Due at 12:00: it waits for confirmation instead of a routine focus.
        let due = try fixture(scheduleAt: 12)
        var progress = due.store.onboardingProgress
        progress.currentStep = .ready
        #expect(await due.store.onboardingFirstFocus(for: progress) == nil)
        try await due.store.completeOnboarding(progress)
        #expect(due.store.sessionState.activeIntent?.source != .routine)

        // Due at 15:00: Finish Setup begins the routine focus now.
        let later = try fixture(scheduleAt: 15)
        progress = later.store.onboardingProgress
        progress.currentStep = .ready
        #expect(
            await later.store.onboardingFirstFocus(for: progress) == .atFinish
        )
        try await later.store.completeOnboarding(progress)
        #expect(
            later.store.sessionState.activeIntent?.source == .routine
        )
    }

    @Test(
        "Stop for Today suppresses a Schedule due as the next workday starts, so Ready still names that start",
        arguments: [
            // Thursday 12:00 UTC, inside the stopped workday.
            Date(timeIntervalSince1970: 43_200),
            // Thursday 18:00 UTC, after it ended; the stop still holds.
            Date(timeIntervalSince1970: 64_800),
        ]
    )
    @MainActor
    func readyNamesStartWhenStopSuppressesSchedule(now: Date) async throws {
        // Stopped on Thursday; a Schedule is due Friday at 09:00, exactly
        // as Friday's workday starts.
        var configuration = Self.workweek()
        configuration.scheduleRules = [
            ScheduleRule(
                id: UUID(),
                revision: 0,
                kind: .focus,
                weekdays: [.friday],
                localStartTime: LocalTime(hour: 9, minute: 0),
                duration: 50 * 60,
                enabled: true,
                startPolicy: .notify,
                gracePeriod: 10 * 60,
                timeZoneMode: .floatingLocal
            ),
        ]
        try configuration.validate()
        let window = try #require(
            WorkWindowResolver.match(
                at: Date(timeIntervalSince1970: 43_200),
                rules: configuration.workdayRules,
                timeZone: TimeZone(secondsFromGMT: 0)!
            )
        )
        let logicalWorkdayID = UUID()
        let fixture = OnboardingStoreFixture(
            configuration: configuration,
            sessionState: Self.session(
                automation: .stoppedForLogicalWorkday(logicalWorkdayID),
                instance: WorkdayInstance(
                    id: UUID(),
                    logicalWorkdayID: logicalWorkdayID,
                    match: window
                )
            ),
            wallTime: now
        )
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready

        #expect(
            await fixture.store.onboardingFirstFocus(for: progress)
                == .atWorkdayStart(
                    Date(timeIntervalSince1970: 118_800),
                    timeZoneIdentifier:
                        TimeZone(secondsFromGMT: 0)!.identifier
                )
        )

        try await fixture.store.completeOnboarding(progress)
        #expect(fixture.store.sessionState.activeIntent == nil)

        // The Schedule reconciles first, while the stop still holds, and
        // records the occurrence as suppressed; then the routine enters
        // Friday's workday and begins the focus.
        fixture.clock.advance(to: Date(timeIntervalSince1970: 118_800))
        await fixture.store.synchronizeRuntime()
        #expect(fixture.store.sessionState.pendingScheduleOccurrence == nil)
        #expect(
            fixture.store.sessionState.activeIntent?.source == .routine
        )
        #expect(
            fixture.store.sessionState.activeIntent?.kind == .focus
        )
    }

    @Test("A Stop for Today from an earlier workday suppresses a Schedule due now, so Ready promises the focus")
    @MainActor
    func readyPromisesFocusWhenEarlierStopSuppressesSchedule() async throws {
        // Thursday 12:00 UTC; the stop belongs to Wednesday's workday and a
        // Schedule is due now.
        var configuration = Self.workweek()
        configuration.scheduleRules = [
            ScheduleRule(
                id: UUID(),
                revision: 0,
                kind: .focus,
                weekdays: [.thursday],
                localStartTime: LocalTime(hour: 12, minute: 0),
                duration: 50 * 60,
                enabled: true,
                startPolicy: .notify,
                gracePeriod: 10 * 60,
                timeZoneMode: .floatingLocal
            ),
        ]
        try configuration.validate()
        let wednesday = try #require(
            WorkWindowResolver.match(
                at: Date(timeIntervalSince1970: -43_200),
                rules: configuration.workdayRules,
                timeZone: TimeZone(secondsFromGMT: 0)!
            )
        )
        let logicalWorkdayID = UUID()
        let fixture = OnboardingStoreFixture(
            configuration: configuration,
            sessionState: Self.session(
                automation: .stoppedForLogicalWorkday(logicalWorkdayID),
                instance: WorkdayInstance(
                    id: UUID(),
                    logicalWorkdayID: logicalWorkdayID,
                    match: wednesday
                )
            )
        )
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready

        #expect(
            await fixture.store.onboardingFirstFocus(for: progress) == .atFinish
        )

        // Finish Setup reconciles the Schedule while still stopped, which
        // suppresses the occurrence; the routine then enters Thursday.
        try await fixture.store.completeOnboarding(progress)

        #expect(fixture.store.sessionState.pendingScheduleOccurrence == nil)
        #expect(fixture.store.sessionState.automation == .running)
        #expect(
            fixture.store.sessionState.activeIntent?.source == .routine
        )
        #expect(
            fixture.store.sessionState.activeIntent?.kind == .focus
        )
    }

    @Test("Setup reopened over an older build's finished setup keeps a pause the user chose")
    @MainActor
    func reopenedSetupKeepsPauseOverOlderResumeRequest() async throws {
        let configuration = Self.workweek()
        // Builds before this one kept the resume request in finished setup.
        var older = OnboardingProgress.completed(
            configuration: configuration,
            launchAtLoginEnabled: false
        )
        older.requestAutomationResumeOnCompletion()
        let fixture = OnboardingStoreFixture(
            configuration: configuration,
            sessionState: Self.session(
                automation: .paused(until: .indefinitely)
            ),
            onboardingProgress: older
        )
        // The Window menu opens setup on the finished draft.
        let reopened = fixture.store.onboardingProgress

        #expect(await fixture.store.onboardingFirstFocus(for: reopened) == nil)

        try await fixture.store.completeOnboarding(reopened)

        #expect(
            fixture.store.sessionState.automation
                == .paused(until: .indefinitely)
        )
        #expect(fixture.store.sessionState.activeIntent == nil)
    }

    @Test(
        "A Schedule that starts before a later workday start takes that turn only if it can still start",
        arguments: [TimeInterval(10 * 60), 0]
    )
    @MainActor
    func readyOmitsStartAScheduleStillHolds(
        gracePeriod: TimeInterval
    ) async throws {
        // Thursday 18:00 UTC. Friday's date override starts at 09:30, while
        // an automatic Schedule focus runs 09:00–09:50. With ten minutes of
        // grace it starts at 09:00 and still runs at 09:30; with none it
        // expires as it comes due, so the routine begins at 09:30.
        var configuration = Self.workweek()
        configuration.scheduleRules = [
            ScheduleRule(
                id: UUID(),
                revision: 0,
                kind: .focus,
                weekdays: [.friday],
                localStartTime: LocalTime(hour: 9, minute: 0),
                duration: 50 * 60,
                enabled: true,
                startPolicy: .autoStart,
                gracePeriod: gracePeriod,
                timeZoneMode: .floatingLocal
            ),
        ]
        let zone = TimeZone(secondsFromGMT: 0)!
        let friday = SelectedDayPlanDate(year: 1970, month: 1, day: 2)
        let override = WorkdayDateSnapshot(
            date: friday,
            revision: 0,
            ruleID: UUID(),
            workday: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 570,
                endMinute: 1_020
            ),
            startsAt: try SelectedDayPlanTime.instant(
                on: friday,
                minute: 570,
                in: zone
            ),
            endsAt: try SelectedDayPlanTime.instant(
                on: friday,
                minute: 1_020,
                in: zone
            )
        )
        configuration.workdayCalendar = WorkdayCalendar(
            anchorTimeZoneIdentifier: zone.identifier,
            baselineRules: configuration.workdayRules,
            dateSnapshots: [override]
        )
        try configuration.validate()
        let fixture = OnboardingStoreFixture(
            configuration: configuration,
            wallTime: Date(timeIntervalSince1970: 64_800)
        )
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready

        let holds = gracePeriod > 0
        #expect(
            await fixture.store.onboardingFirstFocus(for: progress)
                == (holds
                    ? nil
                    : .atWorkdayStart(
                        Date(timeIntervalSince1970: 120_600),
                        timeZoneIdentifier: zone.identifier
                    ))
        )

        try await fixture.store.completeOnboarding(progress)

        // At 09:00 the Schedule focus starts, if it can; at 09:30 it still
        // runs, so the routine does not begin its own.
        fixture.clock.advance(to: Date(timeIntervalSince1970: 118_800))
        await fixture.store.synchronizeRuntime()
        #expect(
            fixture.store.sessionState.activeIntent?.source
                == (holds ? .schedule : nil)
        )
        fixture.clock.advance(to: Date(timeIntervalSince1970: 120_600))
        await fixture.store.synchronizeRuntime()
        #expect(
            fixture.store.sessionState.activeIntent?.source
                == (holds ? .schedule : .routine)
        )
    }

    @Test("A clock change while setup is open still lets Finish Setup begin the focus Ready promised")
    @MainActor
    func clockChangeDuringSetupKeepsPromisedFocus() async throws {
        // Thursday 12:00 UTC. While setup is open, the Mac's clock is
        // corrected two minutes ahead; both times lie inside the workday.
        let fixture = OnboardingStoreFixture()
        await fixture.store.startRuntime()
        fixture.clock.changeWallClock(by: 120)
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready

        #expect(
            await fixture.store.onboardingFirstFocus(for: progress) == .atFinish
        )

        try await fixture.store.completeOnboarding(progress)

        #expect(fixture.store.sessionState.automation == .running)
        #expect(
            fixture.store.sessionState.activeIntent?.source == .routine
        )
        #expect(
            fixture.store.sessionState.activeIntent?.kind == .focus
        )
    }

    @Test("Finish Setup before the runtime starts still begins the focus Ready promised")
    @MainActor
    func finishBeforeRuntimeStartsBeginsFocus() async throws {
        // Thursday 12:00 UTC. Setup finishes before `startRuntime()`
        // runs, so automation was never quarantined: the
        // save's own runtime reconcile does that, and records the resume
        // request only then.
        let fixture = OnboardingStoreFixture()
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready
        #expect(fixture.store.sessionState.automation == .running)
        #expect(!progress.shouldResumeAutomationOnCompletion)

        #expect(
            await fixture.store.onboardingFirstFocus(for: progress) == .atFinish
        )

        try await fixture.store.completeOnboarding(progress)

        #expect(fixture.store.sessionState.automation == .running)
        #expect(
            fixture.store.sessionState.activeIntent?.source == .routine
        )
        #expect(
            fixture.store.sessionState.activeIntent?.kind == .focus
        )
    }

    @Test("A workday whose start a clock change skips is followed to its next valid start")
    @MainActor
    func readyAndSettingsFollowSkippedStart() async throws {
        // Vancouver, only Sunday 02:30–04:00. On Thursday 2026-03-05 the
        // next Sunday's 02:30 does not exist (clocks spring forward on
        // March 8), so the next valid start is Sunday March 15.
        let zone = TimeZone(identifier: "America/Vancouver")!
        var configuration = Self.workweek(enabled: [])
        for index in configuration.workdayRules.indices
        where configuration.workdayRules[index].weekday == .sunday {
            let rule = configuration.workdayRules[index]
            configuration.workdayRules[index] = WorkdayRule(
                id: rule.id, revision: 1, weekday: .sunday, enabled: true,
                localStartTime: LocalTime(hour: 2, minute: 30),
                localEndTime: LocalTime(hour: 4, minute: 0)
            )
        }
        configuration.workdayCalendar = WorkdayCalendar(
            anchorTimeZoneIdentifier: zone.identifier,
            baselineRules: configuration.workdayRules
        )
        try configuration.validate()
        let wakes = RecordingRuntimeWakeScheduler()
        let fixture = OnboardingStoreFixture(
            configuration: configuration,
            runtimeScheduler: wakes,
            wallTime: Date(timeIntervalSince1970: 1_772_740_800)
        )
        await fixture.store.startRuntime()

        #expect(fixture.store.workdayIsEnabled)

        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready
        #expect(
            await fixture.store.onboardingFirstFocus(for: progress)
                == .atWorkdayStart(
                    Date(timeIntervalSince1970: 1_773_567_000),
                    timeZoneIdentifier: zone.identifier
                )
        )

        // The runtime reads as far ahead, so it wakes for that start, and
        // the focus begins then.
        try await fixture.store.completeOnboarding(progress)
        #expect(wakes.delays.last == TimeInterval(1_773_567_000 - 1_772_740_800))
        fixture.clock.advance(to: Date(timeIntervalSince1970: 1_773_567_000))
        await fixture.store.synchronizeRuntime()
        #expect(
            fixture.store.sessionState.activeIntent?.source == .routine
        )
        #expect(
            fixture.store.sessionState.activeIntent?.kind == .focus
        )
    }

    @Test("A saved date override counts however far ahead it lies")
    @MainActor
    func readyAndSettingsCountFarDateOverride() async throws {
        // Every recurring day is off; one override on Monday 1970-01-12,
        // eleven days ahead, is the only Workday.
        var configuration = Self.workweek(enabled: [])
        let zone = TimeZone(secondsFromGMT: 0)!
        let date = SelectedDayPlanDate(year: 1970, month: 1, day: 12)
        let override = WorkdayDateSnapshot(
            date: date,
            revision: 0,
            ruleID: UUID(),
            workday: SelectedDayPlanWorkday(
                isEnabled: true,
                startMinute: 600,
                endMinute: 720
            ),
            startsAt: try SelectedDayPlanTime.instant(
                on: date,
                minute: 600,
                in: zone
            ),
            endsAt: try SelectedDayPlanTime.instant(
                on: date,
                minute: 720,
                in: zone
            )
        )
        configuration.workdayCalendar = WorkdayCalendar(
            anchorTimeZoneIdentifier: zone.identifier,
            baselineRules: configuration.workdayRules,
            dateSnapshots: [override]
        )
        try configuration.validate()
        let fixture = OnboardingStoreFixture(configuration: configuration)

        #expect(fixture.store.workdayIsEnabled)

        // Setup turns Friday on; with no store to begin it tomorrow, the
        // saved calendar still reads every recurring day as off.
        var progress = fixture.store.onboardingProgress
        let friday = try #require(
            progress.workdays.firstIndex { $0.weekday == .friday }
        )
        progress.workdays[friday].enabled = true
        progress.currentStep = .ready

        #expect(
            await fixture.store.onboardingFirstFocus(for: progress)
                == .atWorkdayStart(
                    override.startsAt,
                    timeZoneIdentifier: zone.identifier
                )
        )
    }

    @Test("Settings says automation stays off only while no workday is enabled")
    @MainActor
    func settingsNoticeFollowsEnabledWorkdays() {
        #expect(
            !OnboardingStoreFixture(
                configuration: Self.workweek(enabled: [])
            ).store.workdayIsEnabled
        )
        #expect(
            OnboardingStoreFixture(
                configuration: Self.workweek()
            ).store.workdayIsEnabled
        )

        // Today's window counts only while it lasts: Thursday 09:00–11:00
        // has ended by 12:00 and no other day is on.
        let configuration = Self.workweek(enabled: [])
        func instance(endingAt end: Date) -> WorkdayInstance {
            WorkdayInstance(
                id: UUID(),
                logicalWorkdayID: UUID(),
                ruleID: configuration.workdayRules[0].id,
                ruleRevision: 1,
                lineageSegment: 0,
                localDayKey: "1970-01-01",
                startAt: Date(timeIntervalSince1970: 32_400),
                endAt: end,
                timeZoneIdentifier: "GMT",
                utcOffsetAtStart: 0
            )
        }
        #expect(
            !OnboardingStoreFixture(
                configuration: configuration,
                sessionState: Self.session(
                    automation: .running,
                    instance: instance(
                        endingAt: Date(timeIntervalSince1970: 39_600)
                    )
                )
            ).store.workdayIsEnabled
        )
        #expect(
            OnboardingStoreFixture(
                configuration: configuration,
                sessionState: Self.session(
                    automation: .running,
                    instance: instance(
                        endingAt: Date(timeIntervalSince1970: 61_200)
                    )
                )
            ).store.workdayIsEnabled
        )
    }

    @Test("Stop for Today ends when the next workday starts right after it")
    @MainActor
    func readyNamesAdjacentWorkdayAfterStop() async throws {
        // Thursday 09:00–24:00, then Friday 00:00–17:00: the stopped window
        // ends exactly as the next one starts.
        var configuration = Self.workweek(enabled: [.thursday, .friday])
        for index in configuration.workdayRules.indices {
            let rule = configuration.workdayRules[index]
            switch rule.weekday {
            case .thursday:
                configuration.workdayRules[index] = WorkdayRule(
                    id: rule.id, revision: 1, weekday: rule.weekday,
                    enabled: true,
                    localStartTime: LocalTime(hour: 9, minute: 0),
                    localEndTime: LocalTime(hour: 0, minute: 0)
                )
            case .friday:
                configuration.workdayRules[index] = WorkdayRule(
                    id: rule.id, revision: 1, weekday: rule.weekday,
                    enabled: true,
                    localStartTime: LocalTime(hour: 0, minute: 0),
                    localEndTime: LocalTime(hour: 17, minute: 0)
                )
            default:
                break
            }
        }
        let window = try #require(
            WorkWindowResolver.match(
                at: Date(timeIntervalSince1970: 43_200),
                rules: configuration.workdayRules,
                timeZone: TimeZone(secondsFromGMT: 0)!
            )
        )
        #expect(window.endAt == Date(timeIntervalSince1970: 86_400))
        let logicalWorkdayID = UUID()
        let fixture = OnboardingStoreFixture(
            configuration: configuration,
            sessionState: Self.session(
                automation: .stoppedForLogicalWorkday(logicalWorkdayID),
                instance: WorkdayInstance(
                    id: UUID(),
                    logicalWorkdayID: logicalWorkdayID,
                    match: window
                )
            )
        )
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready

        #expect(
            await fixture.store.onboardingFirstFocus(for: progress)
                == .atWorkdayStart(
                    Date(timeIntervalSince1970: 86_400),
                    timeZoneIdentifier: "GMT"
                )
        )

        try await fixture.store.completeOnboarding(progress)
        #expect(fixture.store.sessionState.activeIntent == nil)
        fixture.clock.advance(to: Date(timeIntervalSince1970: 86_400))
        await fixture.store.synchronizeRuntime()
        #expect(
            fixture.store.sessionState.activeIntent?.kind == .focus
        )
    }

    @Test("Ready reads saved plans as Finish Setup's save does, so today stays fixed")
    @MainActor
    func readyFollowsSavedPlanEvidence() async throws {
        // Wednesday 2026-09-16 12:00 UTC, inside setup's recommended
        // workweek. A plan saved for Thursday before setup is evidence of
        // earlier use: the save then begins setup's Workday tomorrow.
        let now = Date(timeIntervalSince1970: 1_789_560_000)
        for savesPlan in [false, true] {
            let m3 = try OnboardingM3Store(now: now, savesPlanForTomorrow: savesPlan)
            defer { m3.remove() }
            let fixture = OnboardingStoreFixture(
                configuration: m3.configuration,
                configurationStoreOverride: m3.store,
                wallTime: now
            )
            await fixture.store.startRuntime()
            var progress = fixture.store.onboardingProgress
            progress.currentStep = .ready

            #expect(
                await fixture.store.onboardingFirstFocus(for: progress)
                    == (savesPlan
                        ? .atWorkdayStart(
                            Date(timeIntervalSince1970: 1_789_635_600),
                            timeZoneIdentifier: "GMT"
                        )
                        : .atFinish)
            )

            try await fixture.store.completeOnboarding(progress)

            #expect(
                (fixture.store.sessionState.activeIntent?.kind == .focus)
                    == !savesPlan
            )
        }
    }

    /// A saved workweek, 09:00–17:00 on `enabled` days.
    private static func workweek(
        enabled: Set<Weekday> = [
            .monday, .tuesday, .wednesday, .thursday, .friday,
        ]
    ) -> GentleLoopConfiguration {
        var configuration = GentleLoopConfiguration.fresh { UUID() }
        for index in configuration.workdayRules.indices {
            let rule = configuration.workdayRules[index]
            configuration.workdayRules[index] = WorkdayRule(
                id: rule.id,
                revision: 1,
                weekday: rule.weekday,
                enabled: enabled.contains(rule.weekday),
                localStartTime: LocalTime(hour: 9, minute: 0),
                localEndTime: LocalTime(hour: 17, minute: 0)
            )
        }
        return configuration
    }

    private static func session(
        automation: AutomationState,
        instance: WorkdayInstance? = nil
    ) -> SessionState {
        SessionState(
            activeIntent: nil,
            automation: automation,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            routineCadenceSequence: 0,
            routineLogicalWorkdayID: instance?.logicalWorkdayID,
            workdayInstances: instance.map { [$0] } ?? [],
            currentWorkdayInstanceID: instance?.id,
            pendingRoutineRest: nil,
            activeRoutineRest: nil,
            completedRoutineOccurrences: [],
            commandResultsByID: [:]
        )
    }

    @Test("A Workday that already exists today stays fixed through setup")
    @MainActor
    func readyKeepsTodaysExistingWorkday() async throws {
        // Thursday is off in the workweek already in place; setup turns it
        // on, which begins tomorrow (today's Workday stays fixed).
        var configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        let tracked: Set<Weekday> = [
            .monday, .tuesday, .wednesday, .friday,
        ]
        for index in configuration.workdayRules.indices {
            let rule = configuration.workdayRules[index]
            configuration.workdayRules[index] = WorkdayRule(
                id: rule.id,
                revision: 1,
                weekday: rule.weekday,
                enabled: tracked.contains(rule.weekday),
                localStartTime: LocalTime(hour: 9, minute: 0),
                localEndTime: LocalTime(hour: 17, minute: 0)
            )
        }
        configuration.workdayCalendar = WorkdayCalendar(
            anchorTimeZoneIdentifier:
                TimeZone(secondsFromGMT: 0)!.identifier,
            baselineRules: configuration.workdayRules
        )
        let fixture = OnboardingStoreFixture(
            configuration: configuration
        )
        await fixture.store.startRuntime()
        var progress = fixture.store.onboardingProgress
        let thursday = try #require(
            progress.workdays.firstIndex { $0.weekday == .thursday }
        )
        progress.workdays[thursday].enabled = true
        progress.currentStep = .ready

        // Friday 1970-01-02 09:00 UTC.
        #expect(
            await fixture.store.onboardingFirstFocus(for: progress)
                == .atWorkdayStart(
                    Date(timeIntervalSince1970: 118_800),
                    timeZoneIdentifier:
                        TimeZone(secondsFromGMT: 0)!.identifier
                )
        )

        try await fixture.store.completeOnboarding(progress)

        #expect(fixture.store.sessionState.automation == .running)
        #expect(fixture.store.sessionState.activeIntent == nil)
    }

    @Test("Quarantine preserves a migrated finite reminder pause")
    @MainActor
    func quarantinePreservesFinitePause() async throws {
        let pauseUntil = Date(timeIntervalSince1970: 50_000)
        let intent = Intent(
            id: UUID(
                uuidString:
                    "00000000-0000-0000-0000-0000000000d6"
            )!,
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 42_600),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: OnboardingStoreFixture.clockScopeID,
                    seconds: 400
                ),
                plannedDuration: 50 * 60
            )
        )
        let fixture = OnboardingStoreFixture(
            sessionState: SessionState(
                activeIntent: intent,
                automation: .paused(until: .date(pauseUntil)),
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            )
        )

        await fixture.store.startRuntime()

        #expect(fixture.store.sessionState.activeIntent == nil)
        #expect(
            fixture.store.sessionState.automation
                == .paused(until: .date(pauseUntil))
        )
        #expect(
            fixture.store.sessionState.completedIntents.last?.reason
                == .accessRestricted
        )

        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready
        try await fixture.store.completeOnboarding(progress)

        #expect(
            fixture.store.sessionState.automation
                == .paused(until: .date(pauseUntil))
        )
        #expect(fixture.store.sessionState.activeIntent == nil)
    }

    @Test("Quarantine preserves a migrated Stop for Today lineage")
    @MainActor
    func quarantinePreservesStoppedWorkday() async throws {
        let logicalWorkdayID = UUID(
            uuidString:
                "00000000-0000-0000-0000-0000000000d7"
        )!
        let workdayID = UUID(
            uuidString:
                "00000000-0000-0000-0000-0000000000d9"
        )!
        var configuration = GentleLoopConfiguration.fresh {
            UUID()
        }
        let thursdayIndex = try #require(
            configuration.workdayRules.firstIndex {
                $0.weekday == .thursday
            }
        )
        let thursday = configuration.workdayRules[thursdayIndex]
        configuration.workdayRules[thursdayIndex] = WorkdayRule(
            id: thursday.id,
            revision: 1,
            weekday: .thursday,
            enabled: true,
            localStartTime: LocalTime(hour: 9, minute: 0),
            localEndTime: LocalTime(hour: 17, minute: 0)
        )
        let workday = WorkdayInstance(
            id: workdayID,
            logicalWorkdayID: logicalWorkdayID,
            ruleID: thursday.id,
            ruleRevision: 1,
            lineageSegment: 0,
            localDayKey: "1970-01-01",
            startAt: Date(timeIntervalSince1970: 32_400),
            endAt: Date(timeIntervalSince1970: 61_200),
            timeZoneIdentifier: "GMT",
            utcOffsetAtStart: 0
        )
        let intent = Intent(
            id: UUID(
                uuidString:
                    "00000000-0000-0000-0000-0000000000d8"
            )!,
            kind: .timedRest,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: Date(timeIntervalSince1970: 42_900),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: OnboardingStoreFixture.clockScopeID,
                    seconds: 700
                ),
                plannedDuration: 10 * 60
            ),
            workdayInstanceID: workdayID
        )
        let fixture = OnboardingStoreFixture(
            configuration: configuration,
            sessionState: SessionState(
                activeIntent: intent,
                automation:
                    .stoppedForLogicalWorkday(logicalWorkdayID),
                completedIntents: [],
                routineCompletedFocusCount: 0,
                routineCadenceSequence: 0,
                routineLogicalWorkdayID: logicalWorkdayID,
                workdayInstances: [workday],
                currentWorkdayInstanceID: workdayID,
                pendingRoutineRest: nil,
                activeRoutineRest: nil,
                completedRoutineOccurrences: [],
                commandResultsByID: [:]
            )
        )

        await fixture.store.startRuntime()

        #expect(fixture.store.sessionState.activeIntent == nil)
        #expect(
            fixture.store.sessionState.automation
                == .stoppedForLogicalWorkday(logicalWorkdayID)
        )

        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready
        try await fixture.store.completeOnboarding(progress)

        #expect(
            fixture.store.sessionState.automation
                == .stoppedForLogicalWorkday(logicalWorkdayID)
        )
        #expect(fixture.store.sessionState.activeIntent == nil)
    }
}

@Suite("Onboarding handoff")
@MainActor
struct OnboardingHandoffTests {
    @Test(
        "An unfinished setup offers only Continue Setup in the popover",
        arguments: [
            AutomationState.running,
            .paused(until: .indefinitely),
        ]
    )
    func unfinishedSetupOffersOnlyContinueSetup(
        automation: AutomationState
    ) async throws {
        let fixture = OnboardingStoreFixture(
            sessionState: SessionState(
                activeIntent: nil,
                automation: automation,
                completedIntents: [],
                routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            )
        )
        #expect(!fixture.store.onboardingProgress.isCompleted)

        let state = fixture.store.status()
        #expect(state.controls == [.continueSetup])
        #expect(state.restExtensionMinutes == nil)

        let popover = StatusPopoverView(
            state: state,
            ambientSnapshot: fixture.store.ambient(
                at: fixture.store.currentDate()
            ),
            send: { _ in }
        )
        #expect(popover.controlAction(.continueSetup) == .openOnboarding)
        #expect(await fixture.store.send(.openOnboarding) == [.openOnboarding])
        // Both window actions still work during setup.
        #expect(popover.footerActions == [.openToday, .openSettings, .quit])
        #expect(await fixture.store.send(.openToday) == [.openOnboarding])
        #expect(await fixture.store.send(.openSettings) == [.openSettings])

        // The controls this replaces are exactly what setup drops.
        for control in [StatusControl.resume, .startFocus, .startRest] {
            #expect(
                !GentleLoopAppStore.isAvailableBeforeOnboardingCompletes(
                    popover.controlAction(control)
                )
            )
        }
    }

    @Test("Every popover control during setup survives the setup gate")
    func setupPopoverControlsPassTheGate() async throws {
        let fixture = OnboardingStoreFixture()
        let state = fixture.store.status()
        let popover = StatusPopoverView(
            state: state,
            ambientSnapshot: fixture.store.ambient(
                at: fixture.store.currentDate()
            ),
            send: { _ in }
        )

        #expect(!state.controls.isEmpty)
        for control in state.controls {
            #expect(
                GentleLoopAppStore.isAvailableBeforeOnboardingCompletes(
                    popover.controlAction(control)
                ),
                "\(control) would be dropped during setup"
            )
        }
    }

    @Test("Finishing setup returns the popover to its normal controls")
    func finishedSetupRestoresNormalControls() async throws {
        // Saturday 12:00 UTC, outside the recommended workweek, so no
        // routine focus begins and the idle controls show.
        let fixture = OnboardingStoreFixture(
            wallTime: Date(timeIntervalSince1970: 216_000)
        )
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready

        try await fixture.store.completeOnboarding(progress)

        let controls = fixture.store.status().controls
        #expect(!controls.contains(.continueSetup))
        #expect(controls.contains(.startFocus))
    }

    @Test("Reset recovery shows no control, since only Quit is honoured")
    func resetRecoveryShowsNoControl() async throws {
        let fixture = OnboardingStoreFixture(
            resetRecoveryPending: true
        )

        #expect(fixture.store.status().controls.isEmpty)
        #expect(await fixture.store.send(.openOnboarding).isEmpty)
        // The footer keeps only Quit, the one action still honoured.
        #expect(popoverFooterActions(fixture.store) == [.quit])
        #expect(await fixture.store.send(.openToday).isEmpty)
        #expect(await fixture.store.send(.openSettings).isEmpty)
        #expect(await fixture.store.send(.quit) == [.terminate])
    }

    @Test(
        "Quit or drain in progress shows no control, setup or not",
        arguments: [false, true]
    )
    func refusalShowsNoControl(drain: Bool) async throws {
        for finished in [false, true] {
            let fixture = OnboardingStoreFixture()
            if finished {
                var progress = fixture.store.onboardingProgress
                progress.currentStep = .ready
                try await fixture.store.completeOnboarding(progress)
            }
            #expect(!fixture.store.status().controls.isEmpty)
            #expect(
                popoverFooterActions(fixture.store)
                    == [.openToday, .openSettings, .quit]
            )

            if drain {
                fixture.store.beginOrderlySubmissionDrain()
            } else {
                fixture.store.requestOrderlyTermination()
            }

            #expect(fixture.store.status().controls.isEmpty)
            #expect(await fixture.store.send(.openOnboarding).isEmpty)
            #expect(await fixture.store.send(.startFocus).isEmpty)
            #expect(popoverFooterActions(fixture.store) == [.quit])
            #expect(await fixture.store.send(.openToday).isEmpty)
            #expect(await fixture.store.send(.openSettings).isEmpty)
        }
    }

    @Test("A restored suppression notice waits until setup finishes")
    func suppressionNoticeWaitsForSetup() async throws {
        let fixture = OnboardingStoreFixture(
            sessionState: SessionState(
                activeIntent: nil,
                automation: .paused(until: .indefinitely),
                completedIntents: [],
                routineCompletedFocusCount: 0,
                routineCadenceSequence: 0,
                routineLogicalWorkdayID: nil,
                workdayInstances: [],
                currentWorkdayInstanceID: nil,
                pendingRoutineRest: nil,
                activeRoutineRest: nil,
                completedRoutineOccurrences: [],
                protectionSuppression: ProtectionSuppressionRecord(
                    source: .routine,
                    confidence: .blocked,
                    suppressedAt: Date(timeIntervalSince1970: 43_000)
                ),
                commandResultsByID: [:]
            )
        )

        // Its Dismiss is exactly what the setup gate drops.
        #expect(fixture.store.sessionState.protectionSuppression != nil)
        #expect(fixture.store.status().protectionSuppression == nil)
        #expect(
            !GentleLoopAppStore.isAvailableBeforeOnboardingCompletes(
                .dismissProtectionSuppression
            )
        )
    }

    @Test("Finish Setup hands off to the main window after the save")
    func finishSetupHandsOffAfterSave() async throws {
        let fixture = OnboardingStoreFixture()
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready
        var events: [String] = []
        var completedAtHandoff: Bool?

        let outcome = await OnboardingView.finishSetup(
            progress,
            store: fixture.store,
            onFinish: {
                events.append("handoff")
                completedAtHandoff =
                    fixture.store.onboardingProgress.isCompleted
            },
            dismiss: { events.append("dismiss") }
        )

        #expect(outcome == .finished)
        #expect(events == ["handoff", "dismiss"])
        #expect(completedAtHandoff == true)
        #expect(fixture.onboardingStore.saved.last?.isCompleted == true)
        // The handoff's window request now reaches the main window.
        #expect(await fixture.store.send(.openToday) == [.openToday])
        #expect(
            AppPresentationPolicy.window(for: .openToday)
                == AppPresentationPolicy.Window.main
        )
    }

    // Proving that a change queued behind Finish Setup needs the Debug-only
    // operation-queue hook.
    #if DEBUG
    @Test("Continue Setup queued behind Finish Setup opens the main window")
    func queuedContinueSetupOpensMainWindow() async throws {
        let fixture = OnboardingStoreFixture()
        let store = fixture.store
        var progress = store.onboardingProgress
        progress.currentStep = .ready
        // Like clicking Continue Setup while Finish Setup is saving: the
        // click is held on the operation queue until Finish Setup is done.
        let interleaving = OperationInterleaving(store: store)
        var effects: [PlatformEffect]?
        var queuedSend: Task<Void, Never>?
        fixture.launchAtLogin.onNextSetEnabled = {
            queuedSend = interleaving.start {
                effects = await store.send(.openOnboarding)
            }
        }
        var events: [String] = []

        let outcome = await OnboardingView.finishSetup(
            progress,
            store: store,
            onFinish: { events.append("handoff") },
            dismiss: { events.append("dismiss") }
        )
        // It runs once the whole of Finish Setup has released the operation.
        await queuedSend?.value

        #expect(interleaving.queuedOnStart == 1)
        #expect(outcome == .finished)
        #expect(events == ["handoff", "dismiss"])
        #expect(effects == [.openToday])
    }

    @Test("A setup step queued behind Finish Setup cannot reopen it")
    func queuedSetupStepCannotReopenFinishedSetup() async throws {
        let fixture = OnboardingStoreFixture()
        let store = fixture.store
        var progress = store.onboardingProgress
        progress.currentStep = .ready
        let unfinishedDraft = progress
        // Like clicking the Ready page's Preview while Finish Setup is
        // saving: Preview first saves the page's unfinished draft, and that
        // save is held on the operation queue until Finish Setup is done.
        let interleaving = OperationInterleaving(store: store)
        var stepError: (any Error)?
        var queuedStep: Task<Void, Never>?
        fixture.launchAtLogin.onNextSetEnabled = {
            queuedStep = interleaving.start {
                do {
                    try await store.saveOnboardingProgress(unfinishedDraft)
                } catch {
                    stepError = error
                }
            }
        }
        var events: [String] = []

        let outcome = await OnboardingView.finishSetup(
            progress,
            store: store,
            onFinish: { events.append("handoff") },
            dismiss: { events.append("dismiss") }
        )
        await queuedStep?.value

        #expect(interleaving.queuedOnStart == 1)
        #expect(outcome == .finished)
        #expect(events == ["handoff", "dismiss"])
        #expect(
            stepError as? GentleLoopConfigurationApplicationError
                == .setupAlreadyCompleted
        )
        #expect(store.onboardingProgress.isCompleted)
        #expect(fixture.onboardingStore.saved.last?.isCompleted == true)
    }
    #endif

    @Test("A setup step saved after Finish Setup cannot reopen it")
    func setupStepAfterFinishSetupCannotReopenIt() async throws {
        let fixture = OnboardingStoreFixture()
        let store = fixture.store
        var progress = store.onboardingProgress
        progress.currentStep = .ready
        try await store.completeOnboarding(progress)
        let savedCount = fixture.onboardingStore.saved.count

        // The page's unfinished draft, as a late Preview would save it.
        await #expect(
            throws: GentleLoopConfigurationApplicationError
                .setupAlreadyCompleted
        ) {
            try await store.saveOnboardingProgress(progress)
        }
        #expect(store.onboardingProgress.isCompleted)
        #expect(fixture.onboardingStore.saved.count == savedCount)

        // A finished draft, as a setup window opened again from the Window
        // menu holds, is still saved.
        try await store.saveOnboardingProgress(store.onboardingProgress)
        #expect(fixture.onboardingStore.saved.count == savedCount + 1)
        #expect(fixture.onboardingStore.saved.last?.isCompleted == true)
    }

    @Test(
        "A quit or drain during Finish Setup closes setup without the handoff",
        arguments: [false, true]
    )
    func finishSetupClosesWithoutHandoffWhenRefusing(
        drain: Bool
    ) async throws {
        let fixture = OnboardingStoreFixture()
        let store = fixture.store
        var progress = store.onboardingProgress
        progress.currentStep = .ready
        // Like Command-Q while Finish Setup is saving: the store begins
        // refusing ordinary actions after the completed setup is saved and
        // before Finish Setup releases the operation.
        var savedBeforeRefusal: Bool?
        fixture.launchAtLogin.onNextIsEnabledRead = {
            savedBeforeRefusal =
                fixture.onboardingStore.saved.last?.isCompleted
            if drain {
                store.beginOrderlySubmissionDrain()
            } else {
                store.requestOrderlyTermination()
            }
        }
        var events: [String] = []

        let outcome = await OnboardingView.finishSetup(
            progress,
            store: store,
            onFinish: { events.append("handoff") },
            dismiss: { events.append("dismiss") }
        )

        #expect(savedBeforeRefusal == true)
        #expect(store.refusesOrdinaryActions)
        #expect(outcome == .closed)
        #expect(events == ["dismiss"])
    }

    @Test("A failed Finish Setup save neither hands off nor dismisses")
    func failedFinishSetupStaysInSetup() async throws {
        let fixture = OnboardingStoreFixture()
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready
        fixture.onboardingStore.failsSaves = true
        var events: [String] = []

        let outcome = await OnboardingView.finishSetup(
            progress,
            store: fixture.store,
            onFinish: { events.append("handoff") },
            dismiss: { events.append("dismiss") }
        )

        #expect(outcome == .failed(feedbackKey: "onboarding.error.finish"))
        #expect(events.isEmpty)
        #expect(!fixture.store.onboardingProgress.isCompleted)
    }

    @Test("Without a handoff, Finish Setup keeps dismissal only")
    func finishSetupWithoutHandoffOnlyDismisses() async throws {
        let fixture = OnboardingStoreFixture()
        var progress = fixture.store.onboardingProgress
        progress.currentStep = .ready
        var events: [String] = []

        let outcome = await OnboardingView.finishSetup(
            progress,
            store: fixture.store,
            onFinish: nil,
            dismiss: { events.append("dismiss") }
        )

        #expect(outcome == .finished)
        #expect(events == ["dismiss"])
        #expect(fixture.store.onboardingProgress.isCompleted)
    }
}

/// The popover footer the production view shows for the store's state.
@MainActor
func popoverFooterActions(_ store: GentleLoopAppStore) -> [AppAction] {
    StatusPopoverView(
        state: store.status(),
        ambientSnapshot: store.ambient(at: store.currentDate()),
        send: { _ in }
    ).footerActions
}

@Suite("Onboarding and Reset")
@MainActor
struct OnboardingResetTests {
    // Proving that a change queued behind another store operation needs the
    // Debug-only operation-queue hook.
    #if DEBUG
    @Test(
        "A Reset confirmed while Finish Setup saves runs after all of it",
        arguments: [true, false]
    )
    func resetDuringFinishSetupRunsAfterIt(
        duringConfigurationSave: Bool
    ) async throws {
        let fixture = OnboardingStoreFixture(persistsConfiguration: true)
        let store = fixture.store
        let configurationStore = try #require(fixture.configurationStore)
        var draft = store.onboardingProgress
        draft.currentStep = .ready
        draft.launchAtLoginEnabled = true
        let progress = draft
        let log = EventLog()
        let interleaving = OperationInterleaving(store: store)
        var effects: [PlatformEffect]?
        var reset: Task<Void, Never>?
        let confirmReset: @MainActor () -> Void = {
            reset = interleaving.start {
                effects = await store.send(.resetGentleLoop)
            }
        }

        let outcome: OnboardingView.FinishSetupOutcome
        if duringConfigurationSave {
            // Like Reset confirmed while the configuration saves: Finish
            // Setup holds the operation and waits on the persistence actor.
            let finish = Task.immediate {
                await OnboardingView.finishSetup(
                    progress,
                    store: store,
                    onFinish: { log.events.append("handoff") },
                    dismiss: { log.events.append("dismiss") }
                )
            }
            confirmReset()
            outcome = await finish.value
        } else {
            // Like Reset confirmed just before setup is marked complete.
            fixture.launchAtLogin.onNextSetEnabled = confirmReset
            outcome = await OnboardingView.finishSetup(
                progress,
                store: store,
                onFinish: { log.events.append("handoff") },
                dismiss: { log.events.append("dismiss") }
            )
        }
        await reset?.value

        #expect(interleaving.queuedOnStart == 1)
        // Finish Setup completed wholly before the Reset began.
        #expect(outcome == .finished)
        #expect(log.events == ["handoff", "dismiss"])
        // Then the Reset left only its own fresh state behind.
        #expect(effects == [.openOnboarding])
        #expect(!store.onboardingProgress.isCompleted)
        #expect(
            fixture.onboardingStore.saved.suffix(2).map(\.isCompleted)
                == [true, false]
        )
        #expect(fixture.onboardingStore.saved.last == store.onboardingProgress)
        #expect(configurationStore.saved.last == store.configuration)
        #expect(!fixture.launchAtLogin.isEnabled)
        #expect(!store.launchAtLoginEnabled)
    }

    @Test("Finish Setup queued behind a Reset is superseded and saves nothing")
    func finishSetupBehindResetIsSuperseded() async throws {
        let fixture = OnboardingStoreFixture()
        let store = fixture.store
        var draft = store.onboardingProgress
        draft.currentStep = .ready
        draft.launchAtLoginEnabled = true
        let stale = draft
        // Like Finish Setup pressed while a confirmed Reset runs: it starts
        // while the Reset holds the operation and queues behind it.
        let interleaving = OperationInterleaving(store: store)
        let log = EventLog()
        var outcome: OnboardingView.FinishSetupOutcome?
        var finish: Task<Void, Never>?
        fixture.launchAtLogin.onNextSetEnabled = {
            finish = interleaving.start {
                outcome = await OnboardingView.finishSetup(
                    stale,
                    store: store,
                    onFinish: { log.events.append("handoff") },
                    dismiss: { log.events.append("dismiss") }
                )
            }
        }

        let effects = await store.send(.resetGentleLoop)
        await finish?.value

        #expect(interleaving.queuedOnStart == 1)
        #expect(effects == [.openOnboarding])
        #expect(outcome == .supersededByReset)
        #expect(log.events.isEmpty)
        // Nothing it submitted was saved; setup stays on the fresh draft.
        #expect(fixture.onboardingStore.saved.allSatisfy { !$0.isCompleted })
        #expect(!fixture.onboardingStore.saved.contains(stale))
        #expect(fixture.onboardingStore.saved.last == store.onboardingProgress)
        #expect(store.onboardingProgress.currentStep == .value)
        #expect(!store.onboardingProgress.isCompleted)
        #expect(!fixture.launchAtLogin.isEnabled)
        #expect(!store.launchAtLoginEnabled)
    }

    @Test("A setup step saved behind a Reset is refused")
    func setupStepBehindResetIsRefused() async throws {
        let fixture = OnboardingStoreFixture()
        let store = fixture.store
        var draft = store.onboardingProgress
        draft.moveForward()
        let stale = draft
        // Like Continue pressed while a confirmed Reset runs.
        let interleaving = OperationInterleaving(store: store)
        var stepError: (any Error)?
        var step: Task<Void, Never>?
        fixture.launchAtLogin.onNextSetEnabled = {
            step = interleaving.start {
                do {
                    try await store.saveOnboardingProgress(stale)
                } catch {
                    stepError = error
                }
            }
        }

        let effects = await store.send(.resetGentleLoop)
        await step?.value

        #expect(interleaving.queuedOnStart == 1)
        #expect(effects == [.openOnboarding])
        #expect(
            stepError as? GentleLoopConfigurationApplicationError
                == .supersededByReset
        )
        #expect(!fixture.onboardingStore.saved.contains(stale))
        #expect(fixture.onboardingStore.saved.last == store.onboardingProgress)
        #expect(store.onboardingProgress.currentStep == .value)
    }

    @Test("Finish Setup queued behind a Settings save conflicts and keeps that save")
    func finishSetupBehindSettingsSaveConflicts() async throws {
        let fixture = OnboardingStoreFixture(persistsConfiguration: true)
        let store = fixture.store
        let configurationStore = try #require(fixture.configurationStore)
        var draft = store.onboardingProgress
        draft.currentStep = .ready
        let submitted = draft
        var settings = GentleLoopConfigurationDraft(store.configuration)
        settings.cadence.focusMinutes =
            settings.cadence.focusMinutes == 45 ? 40 : 45
        let settingsChoice = try settings.configuration()
        // Like Finish Setup pressed while a Settings cadence change saves:
        // the Settings save holds the operation and waits on the
        // persistence actor, and Finish Setup queues behind it.
        let interleaving = OperationInterleaving(store: store)
        let log = EventLog()
        var outcome: OnboardingView.FinishSetupOutcome?
        let settingsSave = Task.immediate {
            try await store.updateConfiguration(settingsChoice)
        }
        let finish = interleaving.start {
            outcome = await OnboardingView.finishSetup(
                submitted,
                store: store,
                onFinish: { log.events.append("handoff") },
                dismiss: { log.events.append("dismiss") }
            )
        }

        try await settingsSave.value
        await finish.value

        #expect(interleaving.queuedOnStart == 1)
        // It was submitted against the replaced revision, so it conflicts
        // instead of writing setup's cadence over the Settings choice.
        #expect(outcome == .failed(feedbackKey: "onboarding.error.finish"))
        #expect(log.events.isEmpty)
        #expect(configurationStore.saved.count == 1)
        #expect(store.configuration.routineCadence
            == settingsChoice.routineCadence)
        #expect(!store.onboardingProgress.isCompleted)
    }

    @Test("A setup preview queued behind a Reset does not start")
    func previewBehindResetDoesNotStart() async throws {
        let fixture = OnboardingStoreFixture()
        let store = fixture.store
        let generation = OnboardingView.draftIdentity(of: store)
        // Like Preview pressed on a setup page while a confirmed Reset
        // runs: it starts while the Reset holds the operation.
        let interleaving = OperationInterleaving(store: store)
        var preview: Task<Void, Never>?
        fixture.launchAtLogin.onNextSetEnabled = {
            preview = interleaving.start {
                _ = await store.send(
                    .startBreakPreview,
                    readIn: generation
                )
            }
        }

        let effects = await store.send(.resetGentleLoop)
        await preview?.value

        #expect(interleaving.queuedOnStart == 1)
        #expect(effects == [.openOnboarding])
        #expect(store.breakPresentation() == nil)
    }
    #endif

    @Test("A draft read before a Reset cannot save once the Reset commits")
    func draftReadBeforeResetIsRefused() async throws {
        let fixture = OnboardingStoreFixture()
        let store = fixture.store
        let generation = OnboardingView.draftIdentity(of: store)
        var draft = store.onboardingProgress
        draft.currentStep = .ready
        draft.launchAtLoginEnabled = true
        let log = EventLog()
        // Like a setup page task, started before the Reset, that reaches
        // its save only after the Reset has committed.
        #expect(await store.send(.resetGentleLoop) == [.openOnboarding])
        let fresh = store.onboardingProgress

        var stepError: (any Error)?
        do {
            try await store.saveOnboardingProgress(draft, readIn: generation)
        } catch {
            stepError = error
        }
        let outcome = await OnboardingView.finishSetup(
            draft,
            readIn: generation,
            store: store,
            onFinish: { log.events.append("handoff") },
            dismiss: { log.events.append("dismiss") }
        )

        #expect(
            stepError as? GentleLoopConfigurationApplicationError
                == .supersededByReset
        )
        #expect(outcome == .supersededByReset)
        #expect(log.events.isEmpty)
        #expect(store.onboardingProgress == fresh)
        #expect(fixture.onboardingStore.saved.last == fresh)
        #expect(!fixture.launchAtLogin.isEnabled)
    }

    @Test("A preview from a page read before a Reset does not start after it")
    func previewFromPageBeforeResetDoesNotStart() async throws {
        let fixture = OnboardingStoreFixture()
        let store = fixture.store
        let generation = OnboardingView.draftIdentity(of: store)
        #expect(await store.send(.resetGentleLoop) == [.openOnboarding])

        _ = await store.send(.startBreakPreview, readIn: generation)
        #expect(store.breakPresentation() == nil)

        // The fresh page's preview still starts.
        _ = await store.send(
            .startBreakPreview,
            readIn: OnboardingView.draftIdentity(of: store)
        )
        #expect(store.breakPresentation()?.isBreakPreview == true)
    }

    @Test("A setup step saved after a Reset settles is accepted")
    func setupStepAfterResetIsAccepted() async throws {
        let fixture = OnboardingStoreFixture()
        let store = fixture.store
        #expect(await store.send(.resetGentleLoop) == [.openOnboarding])
        var next = store.onboardingProgress
        next.moveForward()

        try await store.saveOnboardingProgress(next)

        #expect(store.onboardingProgress == next)
    }

    @Test("Only a committed Reset changes the setup window's draft identity")
    func draftIdentityChangesOnlyOnReset() async throws {
        let fixture = OnboardingStoreFixture()
        let store = fixture.store
        let initial = OnboardingView.draftIdentity(of: store)
        var progress = store.onboardingProgress
        progress.moveForward()
        try await store.saveOnboardingProgress(progress)
        #expect(OnboardingView.draftIdentity(of: store) == initial)

        #expect(await store.send(.resetGentleLoop) == [.openOnboarding])
        let afterReset = OnboardingView.draftIdentity(of: store)
        #expect(afterReset != initial)

        progress = store.onboardingProgress
        progress.currentStep = .ready
        try await store.completeOnboarding(progress)
        #expect(OnboardingView.draftIdentity(of: store) == afterReset)
    }

    #if DEBUG
    @Test("An open setup window starts again from the fresh draft after a Reset")
    func openSetupWindowStartsAgainAfterReset() async throws {
        _ = NSApplication.shared
        let fixture = OnboardingStoreFixture()
        let store = fixture.store
        var ready = store.onboardingProgress
        ready.currentStep = .ready
        try await store.saveOnboardingProgress(ready)
        let log = DraftLog()
        let host = NSHostingView(
            rootView: OnboardingView(
                store: store,
                draftAppearedForTesting: { log.drafts.append($0) }
            )
        )
        host.frame = CGRect(x: 0, y: 0, width: 960, height: 700)
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        try await layOut(host, until: { !log.drafts.isEmpty })
        // The window starts from the saved draft at its last step.
        #expect(log.drafts.map(\.currentStep) == [.ready])

        #expect(await store.send(.resetGentleLoop) == [.openOnboarding])
        try await layOut(host, until: { log.drafts.count >= 2 })

        // It starts again from the Reset's fresh draft, not the old one.
        #expect(log.drafts.count == 2)
        #expect(log.drafts.last == store.onboardingProgress)
        #expect(log.drafts.last?.currentStep == .value)
    }
    #endif
}

/// Lays `host` out until `condition` holds, for at most five seconds.
@MainActor
private func layOut(
    _ host: NSView,
    until condition: () -> Bool
) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    host.layoutSubtreeIfNeeded()
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
        host.layoutSubtreeIfNeeded()
    }
}

@MainActor
private struct OnboardingStoreFixture {
    static let clockScopeID = UUID(
        uuidString:
            "00000000-0000-0000-0000-0000000000c1"
    )!

    let store: GentleLoopAppStore
    let onboardingStore: RecordingOnboardingProgressStore
    let configurationStore: RecordingConfigurationStore?
    let launchAtLogin: RecordingLaunchAtLoginManager
    /// Moves wall and continuous time together, as a running Mac does.
    let clock: OnboardingFixtureClock

    init(
        configuration suppliedConfiguration:
            GentleLoopConfiguration? = nil,
        sessionState suppliedSessionState: SessionState? = nil,
        resetRecoveryPending: Bool = false,
        persistsConfiguration: Bool = false,
        configurationStoreOverride: (any GentleLoopConfigurationStoring)? = nil,
        onboardingProgress suppliedProgress: OnboardingProgress? = nil,
        runtimeScheduler: (any RuntimeWakeScheduling)? = nil,
        sessionPersistence: SessionPersistenceCoordinator? = nil,
        wallTime: Date = Date(timeIntervalSince1970: 43_200)
    ) {
        let configuration = suppliedConfiguration
            ?? GentleLoopConfiguration.fresh {
                UUID()
            }
        let progress = suppliedProgress ?? OnboardingProgress.fresh(
            configuration: configuration,
            launchAtLoginEnabled: false
        )
        let onboardingStore = RecordingOnboardingProgressStore()
        let configurationStore = persistsConfiguration
            ? RecordingConfigurationStore()
            : nil
        let launchAtLogin = RecordingLaunchAtLoginManager()
        let clock = OnboardingFixtureClock(wallTime)
        self.clock = clock
        self.onboardingStore = onboardingStore
        self.configurationStore = configurationStore
        self.launchAtLogin = launchAtLogin
        store = GentleLoopAppStore(
            sessionState: suppliedSessionState
                ?? SessionState(
                    activeIntent: nil,
                    automation: .running,
                    completedIntents: [],
                    routineCompletedFocusCount: 0,
                    commandResultsByID: [:]
                ),
            sessionPersistence: sessionPersistence,
            timeline: try! TodayTimeline(
                axisStart: Date(timeIntervalSince1970: 0),
                axisEnd: Date(timeIntervalSince1970: 86_400),
                observationBoundary: Date(timeIntervalSince1970: 43_200),
                segments: [
                    TimelineSegment(
                        id: "unknown",
                        lane: .observed,
                        category: .unknown,
                        start: Date(timeIntervalSince1970: 0),
                        end: Date(timeIntervalSince1970: 43_200),
                        disposition: .elapsed
                    ),
                ]
            ),
            timeZone: TimeZone(secondsFromGMT: 0)!,
            clock: {
                ClockReading(
                    wallTime: clock.wallTime,
                    continuousTime: ContinuousClockReading(
                        scopeID: Self.clockScopeID,
                        seconds: 1_000 + clock.elapsed
                    )
                )
            },
            configuration: configuration,
            configurationStore: configurationStoreOverride
                ?? configurationStore,
            onboardingProgress: progress,
            onboardingProgressStore: onboardingStore,
            launchAtLoginManager: launchAtLogin,
            runtimeScheduler: runtimeScheduler,
            resetRecoveryPending: resetRecoveryPending,
            makeID: UUID.init
        )
    }
}

/// A Core Data M3 store holding a fresh, unfinished setup, as the live
/// app keeps it.
private struct OnboardingM3Store {
    let root = URL(
        fileURLWithPath: "/private/tmp/gentle-loop-onboarding-test-\(UUID())"
    )
    let repository: CoreDataM3DataRepository
    let store: M3GentleLoopConfigurationStore
    let configuration: GentleLoopConfiguration

    init(now: Date, savesPlanForTomorrow: Bool) throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let identity = UUID()
        let fresh = GentleLoopConfiguration.fresh { UUID() }
        repository = try CoreDataM3DataRepository.open(
            storeURL: root.appending(path: M3DataBootstrap.storeFilename)
        )
        store = M3GentleLoopConfigurationStore(
            repository: repository,
            observationClock: { now },
            timeZone: zone
        )
        configuration = fresh
        // The plan is saved under a workweek that has Thursday on; the
        // Workday is then cleared, leaving the plan as the only evidence.
        var planned = GentleLoopConfigurationDraft(fresh)
        for index in planned.workdays.indices {
            planned.workdays[index].enabled = true
        }
        try repository.install(.init(
            plannedOccurrences: [],
            actualIntervals: [],
            runtime: .init(
                deviceID: identity,
                configuration: try JSONEncoder().encode(
                    savesPlanForTomorrow ? try planned.configuration() : fresh
                ),
                session: nil,
                onboarding: try JSONEncoder().encode(
                    OnboardingProgress.fresh(
                        configuration: fresh,
                        launchAtLoginEnabled: false
                    )
                ),
                activeExecutionID: nil
            ),
            quarantine: [],
            deviceIdentities: [.init(deviceID: identity, createdAt: now)]
        ))
        if savesPlanForTomorrow {
            let plans = PlanCommandService(
                store: M3SelectedDayPlanStore(repository: repository, timeZone: zone),
                workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(
                    configurationStore: store
                )
            )
            let thursday = SelectedDayPlanDate(year: 2026, month: 9, day: 17)
            try plans.save(
                blocks: [.init(
                    id: UUID(), kind: .focus,
                    startMinute: 570, endMinute: 600, note: "Focused work"
                )],
                for: thursday,
                expectedRevision: 0,
                within: try planned.configuration().workday(for: thursday)
            )
            try store.replaceForReset(fresh)
        }
    }

    func remove() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
}

private final class OnboardingFixtureClock: @unchecked Sendable {
    private let start: Date
    private(set) var wallTime: Date
    /// Wall-clock changes that did not pass in continuous time.
    private var wallClockChanges: TimeInterval = 0

    init(_ start: Date) {
        self.start = start
        wallTime = start
    }

    var elapsed: TimeInterval {
        wallTime.timeIntervalSince(start) - wallClockChanges
    }

    func advance(to date: Date) { wallTime = date }

    /// Sets the wall clock, as a clock correction does: no time passes.
    func changeWallClock(by interval: TimeInterval) {
        wallTime = wallTime.addingTimeInterval(interval)
        wallClockChanges += interval
    }
}

#if DEBUG
/// Starts a store change from inside another store operation, such as
/// Finish Setup's.
///
/// `Task.immediate` runs the change on the caller's main-actor turn up to its
/// first suspension, which is the wait on the operation queue. So the change
/// has queued when `start` returns, with no thread blocked and no timeout,
/// however busy the main actor is.
@MainActor
private final class OperationInterleaving {
    private var queued = 0
    /// Changes queued when `start` returned; nil until it has run.
    private(set) var queuedOnStart: Int?

    init(store: GentleLoopAppStore) {
        store.operationQueuedForTesting = { [unowned self] in queued += 1 }
    }

    /// Returns the change's task, for a test that awaits its result.
    @discardableResult
    func start(
        _ change: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        let task = Task.immediate { await change() }
        queuedOnStart = queued
        return task
    }
}
#endif

/// Records a held completion's handoff and dismissal on the main actor.
@MainActor
private final class EventLog {
    var events: [String] = []
}

/// Records each draft a hosted setup window starts from.
@MainActor
private final class DraftLog {
    var drafts: [OnboardingProgress] = []
}

private final class RecordingConfigurationStore:
    GentleLoopConfigurationStoring,
    @unchecked Sendable
{
    private(set) var saved: [GentleLoopConfiguration] = []

    func load() throws -> GentleLoopConfiguration? {
        saved.last
    }

    func save(_ configuration: GentleLoopConfiguration) throws {
        saved.append(configuration)
    }
}

private final class RecordingOnboardingProgressStore:
    OnboardingProgressStoring,
    @unchecked Sendable
{
    struct InjectedSaveFailure: Error {}

    private(set) var saved: [OnboardingProgress] = []
    var failsSaves = false
    /// Runs inside each save, on the persistence actor, before it records.
    var onSave: (@Sendable (OnboardingProgress) -> Void)?

    func load() throws -> OnboardingProgress? {
        saved.last
    }

    func save(_ progress: OnboardingProgress) throws {
        if failsSaves {
            throw InjectedSaveFailure()
        }
        onSave?(progress)
        saved.append(progress)
    }
}

/// Records the delays of the runtime's wakes without running them.
@MainActor
private final class RecordingRuntimeWakeScheduler: RuntimeWakeScheduling {
    private(set) var delays: [TimeInterval] = []

    func schedule(
        after delay: TimeInterval,
        action: @escaping @MainActor () async -> Void
    ) -> any RuntimeWakeCancellation {
        delays.append(delay)
        return Token()
    }

    private final class Token: RuntimeWakeCancellation {
        func cancel() {}
    }
}

@MainActor
private final class RecordingLaunchAtLoginManager:
    LaunchAtLoginManaging
{
    private var enabled = false
    /// Runs once, inside the next `setEnabled`. Finish Setup and Reset call
    /// `setEnabled` while they hold the store's operation; Finish Setup calls
    /// it just before it saves the completed setup.
    var onNextSetEnabled: (@MainActor () -> Void)?
    /// Runs once, inside the next read of `isEnabled`. Finish Setup reads it
    /// after saving the completed setup, while it still holds the operation.
    var onNextIsEnabledRead: (@MainActor () -> Void)?

    var isEnabled: Bool {
        let hook = onNextIsEnabledRead
        onNextIsEnabledRead = nil
        hook?()
        return enabled
    }

    func setEnabled(_ enabled: Bool) throws {
        self.enabled = enabled
        let hook = onNextSetEnabled
        onNextSetEnabled = nil
        hook?()
    }
}
