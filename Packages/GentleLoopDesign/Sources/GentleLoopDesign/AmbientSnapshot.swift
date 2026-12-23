import Foundation

public enum AmbientPhase: String, Equatable, Sendable {
    case night
    case dawn
    case day
    case dusk
}

public enum AmbientOrb: String, Equatable, Sendable {
    case sun
    case moon
}

public enum SolarArcState: String, Equatable, Sendable {
    case preRise
    case onArc
    case postSet
}

public struct AmbientArtisticAnchors: Equatable, Sendable {
    public static let daylightCurrentV1 = AmbientArtisticAnchors(
        version: "daylight-current.clock.v1",
        dawnStartMinute: 300,
        dayStartMinute: 480,
        duskStartMinute: 1_020,
        nightStartMinute: 1_200,
        sunriseMinute: 360,
        apexMinute: 720,
        sunsetMinute: 1_080
    )

    public let version: String
    public let dawnStartMinute: Int
    public let dayStartMinute: Int
    public let duskStartMinute: Int
    public let nightStartMinute: Int
    public let sunriseMinute: Int
    public let apexMinute: Int
    public let sunsetMinute: Int

    public init(
        version: String,
        dawnStartMinute: Int,
        dayStartMinute: Int,
        duskStartMinute: Int,
        nightStartMinute: Int,
        sunriseMinute: Int,
        apexMinute: Int,
        sunsetMinute: Int
    ) {
        self.version = version
        self.dawnStartMinute = dawnStartMinute
        self.dayStartMinute = dayStartMinute
        self.duskStartMinute = duskStartMinute
        self.nightStartMinute = nightStartMinute
        self.sunriseMinute = sunriseMinute
        self.apexMinute = apexMinute
        self.sunsetMinute = sunsetMinute
    }
}

public struct AmbientSnapshot: Equatable, Sendable {
    public let isFallback: Bool
    public let anchorVersion: String
    public let phase: AmbientPhase
    public let orb: AmbientOrb
    public let solarArcState: SolarArcState
    public let localMinuteOfDay: Int
    public let arcProgress: Double
    public let arcHeight: Double

    public init(
        isFallback: Bool,
        anchorVersion: String,
        phase: AmbientPhase,
        orb: AmbientOrb,
        solarArcState: SolarArcState,
        localMinuteOfDay: Int,
        arcProgress: Double,
        arcHeight: Double
    ) {
        self.isFallback = isFallback
        self.anchorVersion = anchorVersion
        self.phase = phase
        self.orb = orb
        self.solarArcState = solarArcState
        self.localMinuteOfDay = localMinuteOfDay
        self.arcProgress = arcProgress
        self.arcHeight = arcHeight
    }
}

public enum AmbientSnapshotResolver {
    public static func resolve(
        at date: Date,
        timeZone: TimeZone,
        anchors: AmbientArtisticAnchors? = .daylightCurrentV1,
        validThrough: Date? = nil
    ) -> AmbientSnapshot {
        resolve(
            at: date,
            timeZone: timeZone,
            anchors: anchors,
            validThrough: validThrough,
            supportedAnchorVersions: [
                AmbientArtisticAnchors.daylightCurrentV1.version,
            ]
        )
    }

    static func resolve(
        at date: Date,
        timeZone: TimeZone,
        anchors: AmbientArtisticAnchors?,
        validThrough: Date?,
        supportedAnchorVersions: Set<String>
    ) -> AmbientSnapshot {
        guard
            date.timeIntervalSinceReferenceDate.isFinite,
            let anchors,
            supportedAnchorVersions.contains(anchors.version),
            validThrough.map({
                $0.timeIntervalSinceReferenceDate.isFinite
                    && date <= $0
            }) ?? true,
            anchors.isValid
        else {
            return fallback
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents(
            [.hour, .minute, .second],
            from: date
        )
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0
        let second = components.second ?? 0
        let minuteOfDay = (hour * 60) + minute
        let preciseMinuteOfDay = Double(minuteOfDay) + (Double(second) / 60)

        let phase: AmbientPhase
        switch minuteOfDay {
        case anchors.dawnStartMinute..<anchors.dayStartMinute:
            phase = .dawn
        case anchors.dayStartMinute..<anchors.duskStartMinute:
            phase = .day
        case anchors.duskStartMinute..<anchors.nightStartMinute:
            phase = .dusk
        default:
            phase = .night
        }

        let arcProgress: Double
        if preciseMinuteOfDay <= Double(anchors.sunriseMinute) {
            arcProgress = 0
        } else if preciseMinuteOfDay <= Double(anchors.apexMinute) {
            let risingDuration = Double(
                anchors.apexMinute - anchors.sunriseMinute
            )
            arcProgress = 0.5 * (
                (preciseMinuteOfDay - Double(anchors.sunriseMinute))
                    / risingDuration
            )
        } else if preciseMinuteOfDay < Double(anchors.sunsetMinute) {
            let settingDuration = Double(
                anchors.sunsetMinute - anchors.apexMinute
            )
            arcProgress = 0.5 + (0.5 * (
                (preciseMinuteOfDay - Double(anchors.apexMinute))
                    / settingDuration
            ))
        } else {
            arcProgress = 1
        }
        let solarArcState: SolarArcState
        if preciseMinuteOfDay < Double(anchors.sunriseMinute) {
            solarArcState = .preRise
        } else if preciseMinuteOfDay <= Double(anchors.sunsetMinute) {
            solarArcState = .onArc
        } else {
            solarArcState = .postSet
        }

        return AmbientSnapshot(
            isFallback: false,
            anchorVersion: anchors.version,
            phase: phase,
            orb: phase == .night ? .moon : .sun,
            solarArcState: solarArcState,
            localMinuteOfDay: minuteOfDay,
            arcProgress: arcProgress,
            arcHeight: sin(.pi * arcProgress)
        )
    }

    private static var fallback: AmbientSnapshot {
        AmbientSnapshot(
            isFallback: true,
            anchorVersion: "daylight-current.static.v1",
            phase: .day,
            orb: .sun,
            solarArcState: .preRise,
            localMinuteOfDay: 720,
            arcProgress: 0,
            arcHeight: 0
        )
    }
}

private extension AmbientArtisticAnchors {
    var isValid: Bool {
        !version.isEmpty
            && (0..<dayStartMinute).contains(dawnStartMinute)
            && (dawnStartMinute..<duskStartMinute).contains(dayStartMinute)
            && (dayStartMinute..<nightStartMinute).contains(duskStartMinute)
            && (duskStartMinute...1_440).contains(nightStartMinute)
            && (0..<apexMinute).contains(sunriseMinute)
            && (sunriseMinute..<sunsetMinute).contains(apexMinute)
            && (apexMinute..<1_440).contains(sunsetMinute)
    }
}
