import Foundation
import Testing

import GentleLoopCore
import GentleLoopDesign
@testable import GentleLoopMacUI

@Suite("Ambient data isolation")
@MainActor
struct AmbientIsolationTests {
    @Test(
        "Fallback and clock ambience cannot mutate product data"
    )
    func ambientResolutionIsReadOnly() async throws {
        let now = Date(timeIntervalSince1970: 1_785_321_600)
        let timeZone = try #require(
            TimeZone(identifier: "America/Vancouver")
        )
        let configuration = GentleLoopConfiguration.fresh(
            makeID: UUID.init
        )
        let session = SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
        let store = GentleLoopAppStore(
            sessionState: session,
            timeline: try TodayTimelineSeedFactory.empty(
                at: now,
                timeZone: timeZone
            ),
            timeZone: timeZone,
            clock: {
                ClockReading(
                    wallTime: now,
                    continuousTime: ContinuousClockReading(
                        scopeID: UUID(
                            uuidString:
                                "00000000-0000-0000-0000-000000001850"
                        )!,
                        seconds: 100
                    )
                )
            },
            configuration: configuration,
            onboardingProgress: .completed(
                configuration: configuration,
                launchAtLoginEnabled: false
            ),
            makeID: UUID.init
        )
        let sessionBefore = store.sessionState
        let configurationBefore = store.configuration
        let onboardingBefore = store.onboardingProgress
        let statusBefore = store.status()
        let timelineBefore = store.timeline
        let insightsBefore = store.insights()
        let diagnosticsBefore =
            await store.diagnostics.supportExportPreview()

        let malformed = AmbientArtisticAnchors(
            version: AmbientArtisticAnchors.daylightCurrentV1.version,
            dawnStartMinute: 300,
            dayStartMinute: 480,
            duskStartMinute: 1_020,
            nightStartMinute: 1_200,
            sunriseMinute: 360,
            apexMinute: 360,
            sunsetMinute: 1_080
        )
        let unsupported = AmbientArtisticAnchors(
            version: "unsupported-test-version",
            dawnStartMinute: 300,
            dayStartMinute: 480,
            duskStartMinute: 1_020,
            nightStartMinute: 1_200,
            sunriseMinute: 360,
            apexMinute: 720,
            sunsetMinute: 1_080
        )
        let fallbacks = [
            AmbientSnapshotResolver.resolve(
                at: now,
                timeZone: timeZone,
                anchors: nil
            ),
            AmbientSnapshotResolver.resolve(
                at: now,
                timeZone: timeZone,
                validThrough: now.addingTimeInterval(-1)
            ),
            AmbientSnapshotResolver.resolve(
                at: now,
                timeZone: timeZone,
                anchors: malformed
            ),
            AmbientSnapshotResolver.resolve(
                at: now,
                timeZone: timeZone,
                anchors: unsupported
            ),
        ]
        _ = store.ambient(at: now)
        _ = store.ambient(at: .distantPast)
        _ = store.ambient(at: .distantFuture)

        #expect(fallbacks.allSatisfy { $0.isFallback })
        #expect(store.sessionState == sessionBefore)
        #expect(store.configuration == configurationBefore)
        #expect(store.onboardingProgress == onboardingBefore)
        #expect(store.status() == statusBefore)
        #expect(store.timeline == timelineBefore)
        #expect(store.insights() == insightsBefore)
        #expect(
            await store.diagnostics.supportExportPreview()
                == diagnosticsBefore
        )
    }
}
