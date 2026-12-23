#if DEBUG
import Foundation
import Observation
import GentleLoopCore

enum TemporalLabClockScope: String, CaseIterable, Equatable {
    case primaryLab
    case autoStart
    case transition
    case lifecycleRecovery
    case deadlineSample

    var title: String {
        switch self {
        case .primaryLab: "Primary Lab clock"
        case .autoStart: "A09 Auto Start fixture clock"
        case .transition: "A10 transition fixture clock"
        case .lifecycleRecovery: "A17 recovery fixture clock"
        case .deadlineSample: "Deadline sample clock"
        }
    }

    var toolbarDescription: String {
        switch self {
        case .primaryLab: "A03 / A08 / A16 / A06 · shared primary Lab only"
        case .autoStart: "A09 owns a separate fixture clock and store."
        case .transition: "A10 owns a separate fixture clock and store."
        case .lifecycleRecovery: "A17 owns a separate fixture clock and store."
        case .deadlineSample: "Deadline uses its own in-memory sample clock."
        }
    }
}

enum TemporalLabNavigationTarget: String, CaseIterable, Identifiable, Equatable {
    case scenario
    case today
    case calendar
    case otherLabsAndTools

    var id: String { rawValue }

    var title: String {
        switch self {
        case .scenario: "Scenario"
        case .today: "Today"
        case .calendar: "Calendar"
        case .otherLabsAndTools: "Other Labs & Tools"
        }
    }

    var systemImage: String {
        switch self {
        case .scenario: "square.stack.3d.up"
        case .today: "sun.max"
        case .calendar: "calendar"
        case .otherLabsAndTools: "ellipsis.circle"
        }
    }

    var anchorID: String { "temporal-lab.anchor.\(rawValue)" }
    var accessibilityIdentifier: String { "temporal-lab.nav.\(rawValue)" }
    var clockScope: TemporalLabClockScope { .primaryLab }
}

struct TemporalLabNavigationState: Equatable {
    private(set) var selection: TemporalLabNavigationTarget = .scenario

    mutating func select(_ target: TemporalLabNavigationTarget) {
        selection = target
    }
}

/// Owns isolated sessions for the compatibility panels for the lifetime of
/// TemporalLabView. Scrolling or selecting a section never closes their stores.
@MainActor @Observable
final class TemporalLabCompatibilitySessionOwner {
    var autoStartSession: M3AutoStartLabSession?
    var transitionSession: M3AutoStartLabSession?
    var manualActionsSession: M3ManualActionsLabSession?

    init(
        autoStartSession: M3AutoStartLabSession? = nil,
        transitionSession: M3AutoStartLabSession? = nil,
        manualActionsSession: M3ManualActionsLabSession? = nil
    ) {
        self.autoStartSession = autoStartSession
        self.transitionSession = transitionSession
        self.manualActionsSession = manualActionsSession
    }

    func close() {
        autoStartSession?.close()
        autoStartSession = nil
        transitionSession?.close()
        transitionSession = nil
        manualActionsSession?.close()
        manualActionsSession = nil
    }
}

enum TemporalLabLayoutData {
    static func executionHistory(from snapshot: M3DataSnapshot) -> [M3ActualInterval] {
        snapshot.actualIntervals.sorted {
            if $0.startedAt != $1.startedAt { return $0.startedAt < $1.startedAt }
            return $0.executionID.uuidString < $1.executionID.uuidString
        }
    }

    static func currentActual(in snapshot: M3DataSnapshot, at date: Date) -> M3ActualInterval? {
        currentActual(
            in: snapshot.actualIntervals,
            activeExecutionID: snapshot.runtime?.activeExecutionID,
            at: date
        )
    }

    static func currentActual(
        in intervals: [M3ActualInterval],
        activeExecutionID: UUID?,
        at date: Date
    ) -> M3ActualInterval? {
        func contains(_ interval: M3ActualInterval) -> Bool {
            interval.startedAt <= date && (interval.endedAt.map { date < $0 } ?? true)
        }

        if let activeExecutionID,
           let active = intervals.first(where: {
               $0.executionID == activeExecutionID && contains($0)
           }) {
            return active
        }
        return intervals
            .filter(contains)
            .max { $0.startedAt < $1.startedAt }
    }
}
#endif
