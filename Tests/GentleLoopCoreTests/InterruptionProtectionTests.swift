import Foundation
import Testing

@testable import GentleLoopCore

@Suite("Interruption protection")
struct InterruptionProtectionTests {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    @Test("An excluded frontmost application reliably blocks")
    func excludedApplicationBlocks() {
        let configuration = InterruptionProtectionConfiguration(
            idleThreshold: 5 * 60,
            excludedBundleIdentifiers: ["com.example.meeting"]
        )

        let result = InterruptionProtectionEvaluator.evaluate(
            configuration: configuration,
            inputs: InterruptionProtectionInputs(
                frontmostBundleIdentifier: "com.example.meeting",
                conditionalContext: nil
            ),
            at: now
        )

        #expect(result.confidence == .blocked)
        #expect(result.reason == .excludedApplication)
    }

    @Test("Disabled conditional detectors can never contribute clear")
    func unavailableConditionalContextIsUnknown() {
        let result = InterruptionProtectionEvaluator.evaluate(
            configuration: .recommended,
            inputs: InterruptionProtectionInputs(
                frontmostBundleIdentifier: "com.example.editor",
                conditionalContext: nil
            ),
            at: now
        )

        #expect(result.confidence == .unknown)
        #expect(result.reason == .conditionalSignalsUnavailable)
    }

    @Test("Only a fresh complete clear observation yields clear")
    func freshConditionalContextCanClear() {
        let result = InterruptionProtectionEvaluator.evaluate(
            configuration: .recommended,
            inputs: InterruptionProtectionInputs(
                frontmostBundleIdentifier: "com.example.editor",
                conditionalContext: ConditionalProtectionObservation(
                    confidence: .clear,
                    observedAt: now.addingTimeInterval(-2)
                )
            ),
            at: now
        )

        #expect(result.confidence == .clear)
        #expect(result.reason == nil)
    }

    @Test("A stale or future detector result is Unknown")
    func staleAndFutureContextAreUnknown() {
        for observedAt in [
            now.addingTimeInterval(-2.001),
            now.addingTimeInterval(0.001),
        ] {
            let result = InterruptionProtectionEvaluator.evaluate(
                configuration: .recommended,
                inputs: InterruptionProtectionInputs(
                    frontmostBundleIdentifier: "com.example.editor",
                    conditionalContext: ConditionalProtectionObservation(
                        confidence: .clear,
                        observedAt: observedAt
                    )
                ),
                at: now
            )

            #expect(result.confidence == .unknown)
            #expect(result.reason == .staleConditionalSignal)
        }
    }

    @Test("A fresh conditional block stays blocked")
    func conditionalBlockIsPreserved() {
        let result = InterruptionProtectionEvaluator.evaluate(
            configuration: .recommended,
            inputs: InterruptionProtectionInputs(
                frontmostBundleIdentifier: "com.example.editor",
                conditionalContext: ConditionalProtectionObservation(
                    confidence: .blocked,
                    observedAt: now
                )
            ),
            at: now
        )

        #expect(result.confidence == .blocked)
        #expect(result.reason == .conditionalSignalBlocked)
    }

    @Test("Protection settings validate privacy and idle bounds")
    func configurationValidation() {
        #expect(InterruptionProtectionConfiguration.recommended.isValid)
        #expect(
            !InterruptionProtectionConfiguration(
                idleThreshold: 59,
                excludedBundleIdentifiers: []
            ).isValid
        )
        #expect(
            !InterruptionProtectionConfiguration(
                idleThreshold: 5 * 60,
                excludedBundleIdentifiers: [
                    "com.example.editor",
                    "com.example.editor",
                ]
            ).isValid
        )
        #expect(
            !InterruptionProtectionConfiguration(
                idleThreshold: 5 * 60,
                excludedBundleIdentifiers: [" com.example.editor"]
            ).isValid
        )
    }
}
