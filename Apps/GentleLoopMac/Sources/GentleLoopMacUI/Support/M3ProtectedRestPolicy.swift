#if DEBUG
import Foundation

import GentleLoopCore

enum M3ProtectedRestSignal: Equatable, Sendable {
    case protected(bundleIdentifier: String)
    case gentleLoop
    case otherNonProtected(bundleIdentifier: String)
    case unknown
    case unavailable
}

struct M3ProtectedRestClearCandidate: Equatable, Sendable {
    let token: UUID
    let generationID: UUID
    let protectedRevision: Int
    let continuousScopeID: UUID
    let startedAtContinuousSeconds: TimeInterval

    func hasElapsed(at reading: ClockReading) -> Bool {
        reading.continuousTime.scopeID == continuousScopeID
            && reading.continuousTime.seconds.isFinite
            && reading.continuousTime.seconds - startedAtContinuousSeconds >= 5
    }
}

enum M3ProtectedRestSignalEffect: Equatable, Sendable {
    case latch(bundleIdentifier: String)
    case neutralGentleLoop
    case candidateStarted(M3ProtectedRestClearCandidate)
    case candidateContinues(M3ProtectedRestClearCandidate)
    case candidateCancelled
    case ignored
}

/// Pure three-value frontmost reducer. It retains only one transient timer
/// candidate and never stores application activity history.
struct M3ProtectedRestPolicy: Sendable {
    private(set) var clearCandidate: M3ProtectedRestClearCandidate?

    mutating func observe(
        _ signal: M3ProtectedRestSignal,
        selectedBundleIdentifier: String?,
        protectedState: M3ProtectedRestState?,
        reading: ClockReading,
        makeID: () -> UUID = UUID.init
    ) -> M3ProtectedRestSignalEffect {
        guard reading.wallTime.timeIntervalSinceReferenceDate.isFinite,
              reading.continuousTime.seconds.isFinite else {
            clearCandidate = nil
            return .candidateCancelled
        }

        switch signal {
        case let .protected(bundleIdentifier):
            clearCandidate = nil
            guard !bundleIdentifier.isEmpty,
                  bundleIdentifier == selectedBundleIdentifier else { return .ignored }
            return .latch(bundleIdentifier: bundleIdentifier)

        case .gentleLoop:
            let hadCandidate = clearCandidate != nil
            clearCandidate = nil
            return hadCandidate ? .candidateCancelled : .neutralGentleLoop

        case let .otherNonProtected(bundleIdentifier):
            guard !bundleIdentifier.isEmpty,
                  let state = protectedState, state.phase == .delayed,
                  selectedBundleIdentifier != nil else {
                clearCandidate = nil
                return .ignored
            }
            return startOrContinue(
                for: state,
                reading: reading,
                makeID: makeID
            )

        case .unknown, .unavailable:
            let hadCandidate = clearCandidate != nil
            clearCandidate = nil
            return hadCandidate ? .candidateCancelled : .ignored
        }
    }

    mutating func reset() {
        clearCandidate = nil
    }

    private mutating func startOrContinue(
        for state: M3ProtectedRestState,
        reading: ClockReading,
        makeID: () -> UUID
    ) -> M3ProtectedRestSignalEffect {
        if let candidate = clearCandidate,
           candidate.generationID == state.generationID,
           candidate.protectedRevision == state.revision,
           candidate.continuousScopeID == reading.continuousTime.scopeID {
            return .candidateContinues(candidate)
        }
        let value = M3ProtectedRestClearCandidate(
            token: makeID(),
            generationID: state.generationID,
            protectedRevision: state.revision,
            continuousScopeID: reading.continuousTime.scopeID,
            startedAtContinuousSeconds: reading.continuousTime.seconds
        )
        clearCandidate = value
        return .candidateStarted(value)
    }
}
#endif
