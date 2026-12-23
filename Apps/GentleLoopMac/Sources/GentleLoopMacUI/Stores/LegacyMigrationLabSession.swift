#if DEBUG
import Foundation
import Observation

enum LegacyMigrationLabPhase: Equatable, Sendable {
    case ready, running, retryAvailable, succeeded(LegacyMigrationLabEvidence), blocked, clearing
}

/// Owns only the current example; replacing or clearing it removes the previous
/// owned copy. It never receives the live repository, preferences, or a clock.
@MainActor @Observable
final class LegacyMigrationLabSession {
    private(set) var phase: LegacyMigrationLabPhase = .ready
    private let runner = LegacyMigrationLabRunner()

    var isBusy: Bool { phase == .running || phase == .clearing }

    func runSuccess() async { await run(failBeforeAdoption: false) }
    func runRecoverableFailure() async { await run(failBeforeAdoption: true) }

    private func run(failBeforeAdoption: Bool) async {
        guard !isBusy else { return }
        phase = .running
        phase = await runner.run(failBeforeAdoption: failBeforeAdoption)
    }

    func retry() async {
        guard phase == .retryAvailable else { return }
        phase = .running
        phase = await runner.retry()
    }

    func clearLabData() async throws {
        guard !isBusy else { throw LegacyMigrationLabError.busy }
        let previous = phase
        phase = .clearing
        do {
            try await runner.clear()
            phase = .ready
        } catch {
            phase = previous
            // The caller gets only a stable reason, never a raw filesystem path.
            throw LegacyMigrationLabError.unsafeExample
        }
    }
}

/// Serial actor keeps file access and import work off the UI actor. No repository
/// escapes an attempt: every successful open is shut down before returning.
private actor LegacyMigrationLabRunner {
    private var scenario: LegacyMigrationLabScenario?

    func run(failBeforeAdoption: Bool) -> LegacyMigrationLabPhase {
        do {
            try clear()
            let example = try LegacyMigrationLabScenario()
            scenario = example
            return .succeeded(try example.migrate(failBeforeAdoption: failBeforeAdoption))
        } catch M3DataBootstrapError.injectedFailure {
            return scenario?.canRetry == true ? .retryAvailable : .blocked
        } catch {
            return .blocked
        }
    }

    func retry() -> LegacyMigrationLabPhase {
        do {
            guard let scenario else { throw LegacyMigrationLabError.retryUnavailable }
            return .succeeded(try scenario.retry())
        } catch { return .blocked }
    }

    func clear() throws {
        try scenario?.clear()
        scenario = nil
    }
}
#endif
