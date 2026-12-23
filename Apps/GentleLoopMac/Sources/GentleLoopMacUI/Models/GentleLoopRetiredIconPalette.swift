import Foundation

/// The Warm/Cool Dock palette from the M3 G3 slice. #60's app-icon style
/// (`GentleLoopIconPreference`) replaced it as the only icon choice, so
/// nothing shows, edits or renders this value any more. It stays a
/// configuration field only so existing configuration bytes and the
/// remaining M3 stack segments keep decoding and round-tripping it; remove
/// it once that stack has landed.
public enum GentleLoopRetiredIconPalette: String, Codable, CaseIterable, Sendable {
    case warm
    case cool
}
