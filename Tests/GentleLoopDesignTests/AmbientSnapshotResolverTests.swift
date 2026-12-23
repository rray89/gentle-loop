import Foundation
import Testing

@testable import GentleLoopDesign

@Suite("Clock-only ambient snapshot")
struct AmbientSnapshotResolverTests {
    private let losAngeles = TimeZone(identifier: "America/Los_Angeles")!

    @Test(
        "Artistic phase boundaries use the approved local-clock anchors",
        arguments: [
            ("04:59", AmbientPhase.night),
            ("05:00", AmbientPhase.dawn),
            ("07:59", AmbientPhase.dawn),
            ("08:00", AmbientPhase.day),
            ("16:59", AmbientPhase.day),
            ("17:00", AmbientPhase.dusk),
            ("19:59", AmbientPhase.dusk),
            ("20:00", AmbientPhase.night),
        ]
    )
    func phaseBoundaries(localTime: String, expected: AmbientPhase) {
        let date = localDate(localTime)

        let snapshot = AmbientSnapshotResolver.resolve(
            at: date,
            timeZone: losAngeles
        )

        #expect(snapshot.phase == expected)
    }

    @Test(
        "Sun arc is at the horizon, apex, and horizon at the approved anchors",
        arguments: [
            ("06:00", 0.0, 0.0),
            ("12:00", 0.5, 1.0),
            ("18:00", 1.0, 0.0),
        ]
    )
    func sunArcAnchors(localTime: String, expectedProgress: Double, expectedHeight: Double) {
        let snapshot = AmbientSnapshotResolver.resolve(
            at: localDate(localTime),
            timeZone: losAngeles
        )

        #expect(abs(snapshot.arcProgress - expectedProgress) < 0.000_001)
        #expect(abs(snapshot.arcHeight - expectedHeight) < 0.000_001)
        #expect(snapshot.orb == .sun)
    }

    @Test("The same instant resolves from the injected time zone")
    func injectedTimeZoneChangesLocalPhase() {
        let instant = Date(timeIntervalSince1970: 1_786_000_000)
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!

        let losAngelesSnapshot = AmbientSnapshotResolver.resolve(
            at: instant,
            timeZone: losAngeles
        )
        let tokyoSnapshot = AmbientSnapshotResolver.resolve(
            at: instant,
            timeZone: tokyo
        )

        #expect(losAngelesSnapshot.localMinuteOfDay == 6)
        #expect(tokyoSnapshot.localMinuteOfDay == 966)
        #expect(losAngelesSnapshot.phase == .night)
        #expect(tokyoSnapshot.phase == .day)
    }

    @Test("An injected anchor version controls phase and arc mapping")
    func injectedAnchorVersionControlsMapping() {
        let anchors = AmbientArtisticAnchors(
            version: "test.shifted.v1",
            dawnStartMinute: 0,
            dayStartMinute: 360,
            duskStartMinute: 720,
            nightStartMinute: 1_080,
            sunriseMinute: 120,
            apexMinute: 480,
            sunsetMinute: 960
        )

        let snapshot = AmbientSnapshotResolver.resolve(
            at: localDate("07:00"),
            timeZone: losAngeles,
            anchors: anchors,
            validThrough: nil,
            supportedAnchorVersions: [anchors.version]
        )

        #expect(snapshot.anchorVersion == "test.shifted.v1")
        #expect(snapshot.phase == .day)
        #expect(abs(snapshot.arcProgress - (5.0 / 12.0)) < 0.000_001)
    }

    @Test(
        "Sun visibility is bounded to the versioned arc",
        arguments: [
            ("05:59", SolarArcState.preRise),
            ("06:00", SolarArcState.onArc),
            ("18:00", SolarArcState.onArc),
            ("18:01", SolarArcState.postSet),
        ]
    )
    func sunVisibility(localTime: String, expected: SolarArcState) {
        let snapshot = AmbientSnapshotResolver.resolve(
            at: localDate(localTime),
            timeZone: losAngeles
        )

        #expect(snapshot.solarArcState == expected)
    }

    @Test("Malformed anchors use the designed static fallback")
    func malformedAnchorsFallBack() {
        let malformed = AmbientArtisticAnchors(
            version: "malformed",
            dawnStartMinute: 300,
            dayStartMinute: 480,
            duskStartMinute: 1_020,
            nightStartMinute: 1_200,
            sunriseMinute: 360,
            apexMinute: 360,
            sunsetMinute: 1_080
        )

        let snapshot = AmbientSnapshotResolver.resolve(
            at: localDate("12:00"),
            timeZone: losAngeles,
            anchors: malformed
        )

        #expect(snapshot.isFallback)
        #expect(snapshot.anchorVersion == "daylight-current.static.v1")
        #expect(snapshot.solarArcState == .preRise)
        #expect(snapshot.arcProgress == 0)
        #expect(snapshot.arcHeight == 0)
    }

    @Test("Missing, stale, and unsupported inputs use the static fallback")
    func unavailableInputsFallBack() {
        let now = localDate("12:00")
        let unsupported = AmbientArtisticAnchors(
            version: "daylight-current.clock.future",
            dawnStartMinute: 300,
            dayStartMinute: 480,
            duskStartMinute: 1_020,
            nightStartMinute: 1_200,
            sunriseMinute: 360,
            apexMinute: 720,
            sunsetMinute: 1_080
        )
        let snapshots = [
            AmbientSnapshotResolver.resolve(
                at: now,
                timeZone: losAngeles,
                anchors: nil
            ),
            AmbientSnapshotResolver.resolve(
                at: now,
                timeZone: losAngeles,
                validThrough: now.addingTimeInterval(-1)
            ),
            AmbientSnapshotResolver.resolve(
                at: now,
                timeZone: losAngeles,
                anchors: unsupported
            ),
        ]

        #expect(snapshots.allSatisfy { $0.isFallback })
        #expect(
            snapshots.allSatisfy {
                $0.anchorVersion == "daylight-current.static.v1"
            }
        )
    }

    private func localDate(_ localTime: String) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = losAngeles

        let parts = localTime.split(separator: ":").map { Int($0)! }
        return calendar.date(from: DateComponents(
            year: 2026,
            month: 7,
            day: 26,
            hour: parts[0],
            minute: parts[1]
        ))!
    }
}
