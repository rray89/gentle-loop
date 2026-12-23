import Foundation

public struct InterruptionProtectionConfiguration:
    Codable,
    Equatable,
    Sendable
{
    public static let recommended = Self(
        idleThreshold: 5 * 60,
        excludedBundleIdentifiers: []
    )

    public let idleThreshold: TimeInterval
    public let excludedBundleIdentifiers: [String]

    public init(
        idleThreshold: TimeInterval,
        excludedBundleIdentifiers: [String]
    ) {
        self.idleThreshold = idleThreshold
        self.excludedBundleIdentifiers = excludedBundleIdentifiers
    }

    public var isValid: Bool {
        idleThreshold.isFinite
            && (TimeInterval(60)...TimeInterval(15 * 60)).contains(
                idleThreshold
            )
            && idleThreshold
                .truncatingRemainder(dividingBy: 60) == 0
            && excludedBundleIdentifiers.count <= 100
            && Set(excludedBundleIdentifiers).count
                == excludedBundleIdentifiers.count
            && excludedBundleIdentifiers.allSatisfy {
                !$0.isEmpty
                    && $0 == $0.trimmingCharacters(
                        in: .whitespacesAndNewlines
                    )
                    && $0.utf8.count <= 256
            }
    }

    public func excluding(
        bundleIdentifier: String
    ) -> Self {
        guard !excludedBundleIdentifiers.contains(bundleIdentifier)
        else {
            return self
        }
        return Self(
            idleThreshold: idleThreshold,
            excludedBundleIdentifiers:
                (excludedBundleIdentifiers + [bundleIdentifier]).sorted()
        )
    }

    public func including(
        bundleIdentifier: String
    ) -> Self {
        Self(
            idleThreshold: idleThreshold,
            excludedBundleIdentifiers:
                excludedBundleIdentifiers.filter {
                    $0 != bundleIdentifier
                }
        )
    }
}

public enum InterruptionProtectionReason:
    String,
    Codable,
    Equatable,
    Sendable
{
    case excludedApplication
    case conditionalSignalBlocked
    case frontmostApplicationUnavailable
    case conditionalSignalsUnavailable
    case staleConditionalSignal
}

public struct ConditionalProtectionObservation:
    Equatable,
    Sendable
{
    public let confidence: RoutineProtectionConfidence
    public let observedAt: Date

    public init(
        confidence: RoutineProtectionConfidence,
        observedAt: Date
    ) {
        self.confidence = confidence
        self.observedAt = observedAt
    }
}

public struct InterruptionProtectionInputs:
    Equatable,
    Sendable
{
    public let frontmostBundleIdentifier: String?
    public let conditionalContext:
        ConditionalProtectionObservation?

    public init(
        frontmostBundleIdentifier: String?,
        conditionalContext: ConditionalProtectionObservation?
    ) {
        self.frontmostBundleIdentifier = frontmostBundleIdentifier
        self.conditionalContext = conditionalContext
    }
}

public struct InterruptionProtectionEvaluation:
    Equatable,
    Sendable
{
    public let confidence: RoutineProtectionConfidence
    public let reason: InterruptionProtectionReason?

    public init(
        confidence: RoutineProtectionConfidence,
        reason: InterruptionProtectionReason?
    ) {
        self.confidence = confidence
        self.reason = reason
    }
}

public enum InterruptionProtectionEvaluator {
    public static let maximumConditionalSignalAge: TimeInterval = 2

    public static func evaluate(
        configuration: InterruptionProtectionConfiguration,
        inputs: InterruptionProtectionInputs,
        at date: Date
    ) -> InterruptionProtectionEvaluation {
        guard
            configuration.isValid,
            date.timeIntervalSinceReferenceDate.isFinite
        else {
            return unknown(.conditionalSignalsUnavailable)
        }
        guard
            let frontmostBundleIdentifier =
                inputs.frontmostBundleIdentifier,
            !frontmostBundleIdentifier.isEmpty
        else {
            return unknown(.frontmostApplicationUnavailable)
        }
        if configuration.excludedBundleIdentifiers.contains(
            frontmostBundleIdentifier
        ) {
            return InterruptionProtectionEvaluation(
                confidence: .blocked,
                reason: .excludedApplication
            )
        }
        guard let conditionalContext = inputs.conditionalContext else {
            return unknown(.conditionalSignalsUnavailable)
        }
        let age = date.timeIntervalSince(
            conditionalContext.observedAt
        )
        guard
            conditionalContext.observedAt
                .timeIntervalSinceReferenceDate.isFinite,
            age >= 0,
            age <= maximumConditionalSignalAge
        else {
            return unknown(.staleConditionalSignal)
        }

        switch conditionalContext.confidence {
        case .blocked:
            return InterruptionProtectionEvaluation(
                confidence: .blocked,
                reason: .conditionalSignalBlocked
            )
        case .clear:
            return InterruptionProtectionEvaluation(
                confidence: .clear,
                reason: nil
            )
        case .unknown:
            return unknown(.conditionalSignalsUnavailable)
        }
    }

    private static func unknown(
        _ reason: InterruptionProtectionReason
    ) -> InterruptionProtectionEvaluation {
        InterruptionProtectionEvaluation(
            confidence: .unknown,
            reason: reason
        )
    }
}
