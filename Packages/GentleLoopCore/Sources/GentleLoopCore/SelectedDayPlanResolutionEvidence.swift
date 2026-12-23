import Foundation

/// The resolution context recorded when the containing date/revision was
/// authored. These exact strings are evidence, not a request to adopt today's
/// timezone database or normalize an older anchor identifier.
public struct SelectedDayPlanResolutionEvidence: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let anchorTimeZoneIdentifier: String
    public let timeZoneDatabaseVersion: String

    public init(
        version: Int = currentVersion,
        anchorTimeZoneIdentifier: String,
        timeZoneDatabaseVersion: String
    ) {
        self.version = version
        self.anchorTimeZoneIdentifier = anchorTimeZoneIdentifier
        self.timeZoneDatabaseVersion = timeZoneDatabaseVersion
    }

    /// Structural validation deliberately does not consult the current named
    /// zone registry or database. The M3 authority certifies those at authoring.
    public func validateSupportedWire() throws {
        guard version == Self.currentVersion else {
            throw SelectedDayPlanResolutionError.unsupportedEvidenceVersion(version)
        }
        guard !anchorTimeZoneIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !timeZoneDatabaseVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SelectedDayPlanResolutionError.malformedEvidence
        }
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case version, anchorTimeZoneIdentifier, timeZoneDatabaseVersion
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Inspect the discriminator first: an unsupported object must never
        // appear absent or become recoverable as an older backup document.
        version = try container.decode(Int.self, forKey: .version)
        guard version == Self.currentVersion else {
            throw SelectedDayPlanResolutionError.unsupportedEvidenceVersion(version)
        }
        let fields = try decoder.container(keyedBy: FieldKey.self)
        let supported = Set(CodingKeys.allCases.map(\.rawValue))
        guard fields.allKeys.allSatisfy({ supported.contains($0.stringValue) }) else {
            throw SelectedDayPlanResolutionError.malformedEvidence
        }
        anchorTimeZoneIdentifier = try container.decode(String.self, forKey: .anchorTimeZoneIdentifier)
        timeZoneDatabaseVersion = try container.decode(String.self, forKey: .timeZoneDatabaseVersion)
        try validateSupportedWire()
    }

    public func encode(to encoder: any Encoder) throws {
        // Constructor-based callers receive the same wire checks as decoders.
        try validateSupportedWire()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(anchorTimeZoneIdentifier, forKey: .anchorTimeZoneIdentifier)
        try container.encode(timeZoneDatabaseVersion, forKey: .timeZoneDatabaseVersion)
    }

    private struct FieldKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }
}

public enum SelectedDayPlanResolutionError: Error, Equatable, Sendable {
    case unsupportedEvidenceVersion(Int)
    case malformedEvidence
    /// A wall-time-only file store cannot certify a new evidenced revision.
    case resolutionAuthorityRequired
}
