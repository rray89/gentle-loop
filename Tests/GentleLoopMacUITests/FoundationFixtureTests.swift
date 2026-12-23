import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Founder foundation fixture")
struct FoundationFixtureTests {
    @Test("Live bootstrap restores an orderly session into a new process clock")
    @MainActor
    func liveBootstrapRestoresOrderlySession() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(
                path: "gentle-loop-live-bootstrap-\(UUID().uuidString)",
                directoryHint: .isDirectory
            )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let firstScopeID = UUID(
            uuidString: "00000000-0000-0000-0000-0000000005b0"
        )!
        let secondScopeID = UUID(
            uuidString: "00000000-0000-0000-0000-0000000005b1"
        )!
        let firstReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 100_000),
            continuousTime: ContinuousClockReading(
                scopeID: firstScopeID,
                seconds: 1_000
            )
        )
        let first = try AppBootstrap.make(
            configuration: .live,
            liveClock: { firstReading },
            liveTimeZone: TimeZone(
                identifier: "America/Vancouver"
            )!,
            liveDataStoreURL: directory,
            makeID: UUID.init
        )
        var onboarding = first.store.onboardingProgress
        onboarding.currentStep = .ready
        try await first.store.completeOnboarding(onboarding)
        _ = await first.store.send(.startFocus)
        let intentID = try #require(
            first.store.sessionState.activeIntent?.id
        )
        await first.store.prepareForOrderlyShutdown()
        let secondReading = ClockReading(
            wallTime: Date(timeIntervalSince1970: 100_060),
            continuousTime: ContinuousClockReading(
                scopeID: secondScopeID,
                seconds: 10
            )
        )

        let second = try AppBootstrap.make(
            configuration: .live,
            liveClock: { secondReading },
            liveTimeZone: TimeZone(
                identifier: "America/Vancouver"
            )!,
            liveDataStoreURL: directory,
            makeID: UUID.init
        )

        #expect(second.store.dataStoreURL == directory)
        #expect(second.store.sessionState.activeIntent?.id == intentID)
        #expect(second.store.status().remainingSeconds == 2_940)
        #expect(
            FileManager.default.fileExists(
                atPath: directory
                    .appending(path: M3DataBootstrap.storeFilename).path
            )
        )
        #expect(!FileManager.default.fileExists(atPath: directory
            .appending(path: "session-v1.json").path))
    }

    @Test("The afternoon fixture is internally honest and leaves 32 minutes")
    func afternoonFixture() throws {
        let configuration = UIFixtureConfiguration(
            host: .today,
            fixture: .focusAfternoon,
            wallTime: Date(timeIntervalSince1970: 1_785_100_680),
            timeZoneIdentifier: "America/Vancouver",
            appearance: .light,
            temporaryStoreURL: URL(
                fileURLWithPath: "/private/tmp/gentle-loop-fixture"
            )
        )

        let fixture = try FoundationFixtureFactory.make(configuration)

        #expect(fixture.sessionState.activeIntent?.kind == .focus)
        #expect(fixture.sessionState.activeIntent?.authoritativeRemainingDuration(
            at: configuration.clockReading
        ) == 1_920)
        #expect(fixture.timeline.elapsedDuration(for: .activeUse) == 15_660)
        #expect(fixture.timeline.elapsedDuration(
            for: .breakScreenVisible
        ) == 2_220)
        #expect(fixture.timeline.elapsedDuration(for: .away) == 1_200)
        #expect(fixture.timeline.elapsedDuration(for: .unknown) == 0)
        #expect(fixture.timeline.elapsedObservedDuration == 19_080)
        #expect(
            fixture.timeline.segments(in: .observed).last?.end
                == fixture.timeline.observationBoundary
        )
        #expect(
            fixture.timeline.segments(in: .planned)
                .filter { $0.disposition == .scheduled }
                .map(\.id)
                == ["scheduled-rest", "scheduled-focus"]
        )
        #expect(fixture.ambientSnapshot.phase == .day)
        #expect(abs(fixture.ambientSnapshot.arcProgress - (83.0 / 120.0))
            < 0.000_001)
        let insights = HistoryAggregator.summarize(
            fixture.sessionState,
            through: configuration.wallTime
        )
        #expect(insights.count == 6)
        #expect(
            insights.filter { $0.localDayKey != "2026-07-26" }
                .allSatisfy {
                    $0.activeUseDuration > 0
                        && $0.awayDuration > 0
                }
        )
    }

    @Test("Bootstrap keeps fixture hosting separate from live product state", .enabled(if: AppBuildCapabilities.allowsFixtures, "Requires the Debug-only fixture bootstrap"))
    @MainActor
    func bootstrapSeparatesFixtureAndLiveState() throws {
        let wallTime = Date(timeIntervalSince1970: 1_785_100_680)
        let fixtureConfiguration = UIFixtureConfiguration(
            host: .popover,
            fixture: .focusAfternoon,
            wallTime: wallTime,
            timeZoneIdentifier: "America/Vancouver",
            appearance: .dark,
            temporaryStoreURL: URL(
                fileURLWithPath: "/private/tmp/gentle-loop-bootstrap-\(UUID().uuidString)"
            )
        )
        defer { try? FileManager.default.removeItem(at: fixtureConfiguration.temporaryStoreURL) }
        // Read before the bootstrap creates the folder: standardizedFileURL
        // drops "/private" only once the folder exists, so a folder left by an
        // earlier run used to decide whether the comparison below held.
        let expectedStoreURL = fixtureConfiguration.temporaryStoreURL.standardizedFileURL
        #expect(!FileManager.default.fileExists(atPath: fixtureConfiguration.temporaryStoreURL.path))

        let fixtureBootstrap = try AppBootstrap.make(
            configuration: .uiTest(fixtureConfiguration),
            liveClock: { fixtureConfiguration.clockReading },
            liveTimeZone: TimeZone(secondsFromGMT: 0)!,
            makeID: UUID.init
        )
        let liveBootstrap = try AppBootstrap.make(
            configuration: .live,
            liveClock: { fixtureConfiguration.clockReading },
            liveTimeZone: TimeZone(secondsFromGMT: 0)!,
            makeID: UUID.init
        )

        #expect(fixtureBootstrap.host == .popover)
        #expect(fixtureBootstrap.store.onboardingProgress.isCompleted)
        #expect(fixtureBootstrap.appearance == .dark)
        #expect(fixtureBootstrap.store.isPreview)
        #expect(fixtureBootstrap.store.status().remainingMinutes == 32)
        #expect(
            fixtureBootstrap.store.configuration.workdayRules.count
                == Weekday.allCases.count
        )
        #expect(
            fixtureBootstrap.store.configuration.workdayRules
                .allSatisfy { !$0.enabled }
        )
        #expect(
            fixtureBootstrap.store.configuration.workdayRules.first?.id
                == UUID(
                    uuidString:
                        "00000000-0000-0000-0000-000000000001"
                )
        )
        #expect(fixtureBootstrap.store.dataStoreURL == expectedStoreURL)
        #expect(
            FileManager.default.fileExists(
                atPath: fixtureConfiguration.temporaryStoreURL.path
            )
        )
        #expect(liveBootstrap.host == nil)
        #expect(liveBootstrap.appearance == .system)
        #expect(!liveBootstrap.store.isPreview)
        #expect(liveBootstrap.store.dataStoreURL == nil)
        #expect(liveBootstrap.store.sessionState.activeIntent == nil)
        #expect(!liveBootstrap.store.onboardingProgress.isCompleted)
        #expect(
            liveBootstrap.store.timeline.elapsedDuration(for: .unknown)
                == liveBootstrap.store.timeline
                    .observationBoundary
                    .timeIntervalSince(liveBootstrap.store.timeline.axisStart)
        )
    }

    @Test("A sleeping fixture reconciles an elapsed phase as away", .enabled(if: AppBuildCapabilities.allowsFixtures, "Requires the Debug-only fixture bootstrap"))
    @MainActor
    func sleepingFixtureAppliesLifecycleToDeadline() throws {
        let configuration = UIFixtureConfiguration(
            host: .popover,
            fixture: .focusAfternoon,
            wallTime: Date(timeIntervalSince1970: 1_785_102_600),
            timeZoneIdentifier: "America/Vancouver",
            appearance: .dark,
            lifecycle: .sleeping,
            temporaryStoreURL: URL(
                fileURLWithPath:
                    "/private/tmp/gentle-loop-sleeping-deadline"
            )
        )
        let bootstrap = try AppBootstrap.make(
            configuration: .uiTest(configuration),
            liveClock: { configuration.clockReading },
            liveTimeZone: TimeZone(secondsFromGMT: 0)!,
            makeID: UUID.init
        )

        #expect(bootstrap.store.status().phase == .ready)
        #expect(
            bootstrap.store.sessionState.completedIntents.last?.reason
                == .elapsedWhileAway
        )
    }
}
