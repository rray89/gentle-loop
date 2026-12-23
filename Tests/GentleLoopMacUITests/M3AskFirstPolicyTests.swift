#if DEBUG
import Foundation
import Testing

@testable import GentleLoopMacUI

@Suite("M3-A08 Ask First policy")
struct M3AskFirstPolicyTests {
    @Test("Asymmetric topology asks, confirms same type, and starts Rest to Focus")
    func asymmetricTopology() {
        #expect(M3AskFirstPolicy.decision(from: nil, to: .focus, topology: .asymmetric) == .ask)
        #expect(M3AskFirstPolicy.decision(from: .idle, to: .rest, topology: .asymmetric) == .ask)
        #expect(M3AskFirstPolicy.decision(from: .focus, to: .rest, topology: .asymmetric) == .ask)
        #expect(M3AskFirstPolicy.decision(from: .rest, to: .focus, topology: .asymmetric) == .autoStart)
        #expect(M3AskFirstPolicy.decision(from: .focus, to: .focus, topology: .asymmetric) == .confirmSameType)
        #expect(M3AskFirstPolicy.decision(from: .rest, to: .rest, topology: .asymmetric) == .confirmSameType)
    }

    @Test("Symmetric trial asks for Rest to Focus without changing other outcomes")
    func symmetricTopology() {
        #expect(M3AskFirstPolicy.decision(from: .rest, to: .focus, topology: .symmetric) == .ask)
        #expect(M3AskFirstPolicy.decision(from: .focus, to: .rest, topology: .symmetric) == .ask)
        #expect(M3AskFirstPolicy.decision(from: .idle, to: .focus, topology: .symmetric) == .ask)
        #expect(M3AskFirstPolicy.decision(from: .focus, to: .focus, topology: .symmetric) == .confirmSameType)
    }

    @Test("Away and lifecycle states never create an Ask First offer")
    func lifecycleStateIsNotActionable() {
        for state: M3ActualKind in [.away, .unavailable, .unknown] {
            #expect(M3AskFirstPolicy.decision(from: state, to: .rest, topology: .asymmetric) == .unavailable)
        }
    }

    @Test("Retry delay is measured from the first ask and allows one final retry")
    func retryDeadlineAndSingleDelivery() {
        let initial = Date(timeIntervalSince1970: 1_000)
        let end = initial.addingTimeInterval(20 * 60)
        let before = M3AskFirstRetryPolicy.decision(
            now: initial.addingTimeInterval(4 * 60 + 59), initialBoundary: initial,
            occurrenceEnd: end, delay: .fiveMinutes, pendingIsOpen: true,
            awayIsActive: false, finalRetryWasDelivered: false
        )
        #expect(before == .wait(until: initial.addingTimeInterval(5 * 60)))

        let due = M3AskFirstRetryPolicy.decision(
            now: initial.addingTimeInterval(5 * 60), initialBoundary: initial,
            occurrenceEnd: end, delay: .fiveMinutes, pendingIsOpen: true,
            awayIsActive: false, finalRetryWasDelivered: false
        )
        #expect(due == .deliverFinalRetry)

        let duplicate = M3AskFirstRetryPolicy.decision(
            now: initial.addingTimeInterval(6 * 60), initialBoundary: initial,
            occurrenceEnd: end, delay: .fiveMinutes, pendingIsOpen: true,
            awayIsActive: false, finalRetryWasDelivered: true
        )
        #expect(duplicate == .alreadyDelivered)
    }

    @Test("Retry is cancelled by Away, closed Pending, Off, or a deadline at occurrence end")
    func retryCancellation() {
        let initial = Date(timeIntervalSince1970: 2_000)
        let end = initial.addingTimeInterval(5 * 60)
        #expect(M3AskFirstRetryPolicy.decision(
            now: initial.addingTimeInterval(1), initialBoundary: initial, occurrenceEnd: end,
            delay: .oneMinute, pendingIsOpen: true, awayIsActive: true,
            finalRetryWasDelivered: false
        ) == .cancelledByAway)
        #expect(M3AskFirstRetryPolicy.decision(
            now: initial.addingTimeInterval(1), initialBoundary: initial, occurrenceEnd: end,
            delay: .oneMinute, pendingIsOpen: false, awayIsActive: false,
            finalRetryWasDelivered: false
        ) == .cancelledByClosedPending)
        #expect(M3AskFirstRetryPolicy.decision(
            now: initial.addingTimeInterval(1), initialBoundary: initial, occurrenceEnd: end,
            delay: .off, pendingIsOpen: true, awayIsActive: false,
            finalRetryWasDelivered: false
        ) == .disabled)
        #expect(M3AskFirstRetryPolicy.decision(
            now: initial.addingTimeInterval(1), initialBoundary: initial, occurrenceEnd: end,
            delay: .fiveMinutes, pendingIsOpen: true, awayIsActive: false,
            finalRetryWasDelivered: false
        ) == .cannotFitBeforeOccurrenceEnd)
        #expect(M3AskFirstRetryPolicy.decision(
            now: end, initialBoundary: initial, occurrenceEnd: end,
            delay: .oneMinute, pendingIsOpen: true, awayIsActive: false,
            finalRetryWasDelivered: false
        ) == .cancelledAtOccurrenceEnd)
    }

    @Test("Start uses only current time inside the planned occurrence")
    func currentTimeStartBoundary() {
        let start = Date(timeIntervalSince1970: 3_000)
        let end = start.addingTimeInterval(10 * 60)
        #expect(!M3AskFirstRetryPolicy.canStartWithoutBackfill(
            at: start.addingTimeInterval(-1), occurrenceStart: start, occurrenceEnd: end
        ))
        #expect(M3AskFirstRetryPolicy.canStartWithoutBackfill(
            at: start, occurrenceStart: start, occurrenceEnd: end
        ))
        #expect(M3AskFirstRetryPolicy.canStartWithoutBackfill(
            at: start.addingTimeInterval(4 * 60), occurrenceStart: start, occurrenceEnd: end
        ))
        #expect(!M3AskFirstRetryPolicy.canStartWithoutBackfill(
            at: end, occurrenceStart: start, occurrenceEnd: end
        ))
    }
}
#endif
