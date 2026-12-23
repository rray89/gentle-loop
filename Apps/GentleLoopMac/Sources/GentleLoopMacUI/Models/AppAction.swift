import Foundation
import GentleLoopCore

public enum AppAction: Equatable, Hashable, Sendable {
    case openToday
    case openOnboarding
    case openSettings
    case pauseReminders
    case resume
    case startFocus
    case startRest
    case startBreakPreview
    case showBreakPresentation
    case beginRoutineRest
    case skipRoutineRest
    case snoozeRoutineRest
    case beginScheduledOccurrence
    case skipScheduledOccurrence
    case snoozeScheduledOccurrence
    case extendRest(by: TimeInterval)
    case stopForToday
    case dismissProtectionSuppression
    case setHistoryRetention(HistoryRetentionPolicy)
    case endCurrentPhase
    case deleteHistory
    case resetGentleLoop
    case quit
}

public enum PlatformEffect: Equatable, Hashable, Sendable {
    case openToday
    case openOnboarding
    case openSettings
    case terminate
}
