#if DEBUG
import Foundation

enum TemporalLabDockLayout {
    static let resizeCoordinateSpace = "temporal-lab.dock-resize-space"
    static let splitterHeight: CGFloat = 12
    static let minimumWorkspaceHeight: CGFloat = 144
    static let minimumCollapsedHeight: CGFloat = 132
    static let minimumExpandedHeight: CGFloat = 184
    static let initialHeight: CGFloat = minimumCollapsedHeight
    static let expandedHeight: CGFloat = minimumExpandedHeight
    static let absoluteMaximumHeight: CGFloat = 360
    static let adjustmentStep: CGFloat = 40

    static func minimumHeight(diagnosticsExpanded: Bool) -> CGFloat {
        diagnosticsExpanded ? minimumExpandedHeight : minimumCollapsedHeight
    }

    static func maximumAllowedHeight(availableHeight: CGFloat, diagnosticsExpanded: Bool) -> CGFloat {
        let minimum = minimumHeight(diagnosticsExpanded: diagnosticsExpanded)
        let workspaceBound = availableHeight - minimumWorkspaceHeight - splitterHeight
        return max(minimum, min(absoluteMaximumHeight, workspaceBound))
    }

    static func constrainedHeight(
        _ requestedHeight: CGFloat,
        availableHeight: CGFloat,
        diagnosticsExpanded: Bool
    ) -> CGFloat {
        let minimum = minimumHeight(diagnosticsExpanded: diagnosticsExpanded)
        return min(max(requestedHeight, minimum), maximumAllowedHeight(
            availableHeight: availableHeight,
            diagnosticsExpanded: diagnosticsExpanded
        ))
    }

    static func adjustedHeight(
        _ currentHeight: CGFloat,
        by delta: CGFloat,
        availableHeight: CGFloat,
        diagnosticsExpanded: Bool
    ) -> CGFloat {
        constrainedHeight(
            currentHeight + delta,
            availableHeight: availableHeight,
            diagnosticsExpanded: diagnosticsExpanded
        )
    }

    static func draggedHeight(
        _ currentHeight: CGFloat,
        verticalTranslation: CGFloat,
        availableHeight: CGFloat,
        diagnosticsExpanded: Bool
    ) -> CGFloat {
        adjustedHeight(
            currentHeight,
            by: -verticalTranslation,
            availableHeight: availableHeight,
            diagnosticsExpanded: diagnosticsExpanded
        )
    }

    static func historyViewportHeight(
        availableContentHeight: CGFloat,
        diagnosticsExpanded: Bool,
        hasHistory: Bool
    ) -> CGFloat {
        guard hasHistory else { return 0 }
        if diagnosticsExpanded {
            return min(92, max(36, availableContentHeight * 0.28))
        }
        return max(36, availableContentHeight - 28)
    }

    static func diagnosticsViewportHeight(
        availableContentHeight: CGFloat,
        historyViewportHeight: CGFloat,
        hasHistory: Bool
    ) -> CGFloat {
        let historyArea = hasHistory ? historyViewportHeight : 34
        return max(58, availableContentHeight - historyArea - 28)
    }
}

enum TemporalLabActionFeedbackPresentation: Equatable {
    case operationalError(String)
    case scenarioNameValidation(String)
    case successMessage(String)
}

struct TemporalLabActionFeedbackState: Equatable {
    static let invalidScenarioNameMessage =
        "Enter a scenario name of 1–80 characters after trimming whitespace."

    var message: String?
    var error: String?
    var scenarioNameError: String?

    var presentation: TemporalLabActionFeedbackPresentation? {
        if let error { return .operationalError(error) }
        if let scenarioNameError { return .scenarioNameValidation(scenarioNameError) }
        if let message { return .successMessage(message) }
        return nil
    }

    mutating func actionSucceeded() {
        error = nil
    }

    mutating func recordFailure(_ error: Error) {
        self.error = "Lab operation failed: \(error)"
        message = nil
    }

    mutating func recordInvalidScenarioName() {
        message = nil
        error = nil
        scenarioNameError = Self.invalidScenarioNameMessage
    }

    mutating func scenarioNameDidChange(to rawName: String) {
        guard scenarioNameError != nil else { return }
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80 else { return }
        scenarioNameError = nil
    }

    mutating func scenarioSaveSucceeded(message: String) {
        scenarioNameError = nil
        error = nil
        self.message = message
    }
}
#endif
