import Foundation

/// A user's explicit selection, independent of the legacy runtime exclusions.
/// CFBundleIdentifier identity is case-insensitive. Keep the original spelling
/// as display metadata, but use one canonical identity for every operation.
/// That identity is also the icon reference; paths and bookmarks are not kept.
public struct ProtectedApplicationSelection:
    Codable, Equatable, Identifiable, Sendable
{
    public let bundleIdentifier: String
    public let displayName: String

    public var id: String { Self.canonicalIdentity(bundleIdentifier) }
    public var iconReference: String { id }

    public init(bundleIdentifier: String, displayName: String) {
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
    }

    var isValid: Bool {
        Self.isValidBundleIdentifier(bundleIdentifier)
            && !Self.isGentleLoop(id)
            && !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !displayName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static let gentleLoopBundleIdentifier = "com.gentleloop.mac"

    /// Either edition of Gentle Loop (canonical identity): never protected, always neutral.
    static func isGentleLoop(_ canonicalIdentity: String) -> Bool {
        canonicalIdentity == gentleLoopBundleIdentifier
            || canonicalIdentity == GentleLoopDataEdition.founderBundleIdentifier
    }

    static func canonicalIdentity(_ bundleIdentifier: String) -> String {
        bundleIdentifier.lowercased()
    }

    static func isValidBundleIdentifier(_ value: String) -> Bool {
        !value.isEmpty
            && !value.unicodeScalars.contains {
                CharacterSet.whitespacesAndNewlines.contains($0)
                    || CharacterSet.controlCharacters.contains($0)
                    || $0 == "/" || $0 == "\\"
            }
    }
}

enum ProtectedApplicationSelectionError: Error, Equatable {
    case invalidApplication
    case gentleLoop
    case duplicate

    var messageKey: String {
        switch self {
        case .invalidApplication: "settings.protected_apps.invalid"
        case .gentleLoop: "settings.protected_apps.self"
        case .duplicate: "settings.protected_apps.duplicate"
        }
    }
}

enum ProtectedApplicationSelectionEditor {
    static func adding(
        _ application: ProtectedApplicationSelection,
        to selections: [ProtectedApplicationSelection]
    ) throws -> [ProtectedApplicationSelection] {
        guard !ProtectedApplicationSelection.isGentleLoop(application.id)
        else {
            throw ProtectedApplicationSelectionError.gentleLoop
        }
        guard application.isValid else {
            throw ProtectedApplicationSelectionError.invalidApplication
        }
        guard !selections.contains(where: { $0.id == application.id }) else {
            throw ProtectedApplicationSelectionError.duplicate
        }
        return selections + [application]
    }

    static func removing(
        bundleIdentifier: String,
        from selections: [ProtectedApplicationSelection]
    ) -> [ProtectedApplicationSelection] {
        let identity = ProtectedApplicationSelection.canonicalIdentity(bundleIdentifier)
        return selections.filter { $0.id != identity }
    }
}
