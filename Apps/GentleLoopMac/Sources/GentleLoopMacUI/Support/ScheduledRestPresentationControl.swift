import Foundation
import Observation

/// How the scheduled Rest in progress is shown. Presentation only: the
/// execution and its records are the same either way.
public enum ScheduledRestPresentationMode: String, Equatable, Sendable {
    /// No overlay; the Rest runs with the menu bar countdown.
    case onScreen
    /// The full-screen break overlay.
    case offScreen

    var toggled: Self { self == .onScreen ? .offScreen : .onScreen }
}

/// What the menu bar binds to while a scheduled Rest is in progress.
@MainActor
public protocol ScheduledRestPresentationControlling: AnyObject {
    /// nil when no scheduled Rest is presented.
    var restPresentationMode: ScheduledRestPresentationMode? { get }
    func toggleRestPresentation()
}

/// The screen that owns the scheduled Rest's presentation.
@MainActor
protocol ScheduledRestPresentationTarget: AnyObject {
    func setRestPresentation(_ mode: ScheduledRestPresentationMode)
}

/// One per executor, stable across runs: each run's rest screen publishes
/// into it, so the menu bar keeps a single object to observe.
@MainActor
@Observable
public final class ScheduledRestPresentationController: ScheduledRestPresentationControlling {
    public private(set) var restPresentationMode: ScheduledRestPresentationMode?
    @ObservationIgnored private weak var target: (any ScheduledRestPresentationTarget)?

    public init() {}

    public func toggleRestPresentation() {
        guard let mode = restPresentationMode, let target else { return }
        target.setRestPresentation(mode.toggled)
    }

    /// A screen reports its current mode; nil withdraws it. A screen that no
    /// longer owns the control cannot clear its successor's mode.
    func publish(_ mode: ScheduledRestPresentationMode?, from screen: any ScheduledRestPresentationTarget) {
        if mode == nil {
            guard target == nil || target === screen else { return }
            target = nil
        } else {
            target = screen
        }
        if restPresentationMode != mode { restPresentationMode = mode }
    }
}
