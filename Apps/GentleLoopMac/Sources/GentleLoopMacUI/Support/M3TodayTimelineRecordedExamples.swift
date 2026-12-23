#if DEBUG
import Foundation
import GentleLoopCore

/// Records bounded examples with the existing services before the Lab reader
/// detaches its private repository. No live monitor or runtime owner survives.
@MainActor
enum M3TodayTimelineRecordedExamples {
    enum Example {
        case pendingAway
        case trackingEnd
    }

    static func prepare(_ example: Example, in repository: CoreDataM3DataRepository) throws -> Date {
        try repository.install(try M3AskFirstLabScenario.make(identity: UUID()))
        let start = M3AskFirstLabScenario.start
        let scopeID = UUID()
        func reading(_ date: Date) -> ClockReading {
            .init(wallTime: date, continuousTime: .init(
                scopeID: scopeID, seconds: date.timeIntervalSince(start)
            ))
        }

        let service = M3AskFirstRuntimeService(repository: repository)
        _ = try service.advance(at: reading(start), topology: .asymmetric, retryDelay: .off)
        guard let pending = try M3PendingPayload.current(in: repository.loadSnapshot().actionEvents) else {
            throw M3TodayTimelineError.invalidEvidence
        }
        _ = try service.startPending(
            expected: .init(pending), at: reading(start.addingTimeInterval(60))
        )
        _ = try service.advance(
            at: reading(start.addingTimeInterval(20 * 60)), topology: .asymmetric, retryDelay: .off
        )

        switch example {
        case .pendingAway:
            let boundaryAt = start.addingTimeInterval(21 * 60)
            let actions = M3RuntimeActionService(
                repository: repository, admission: M3RuntimeActionService.a03Admission
            )
            let away = try M3AwayCoordinator(
                repository: repository,
                planSelector: ConfigurationM3AwayPlanSelector(
                    repository: repository, fallbackTimeZone: M3AskFirstLabScenario.timeZone
                ),
                readClock: { reading(boundaryAt) },
                applyRuntime: { try actions.apply($0) }
            )
            _ = try away.receive(away.makeLabBoundary(
                change: .reasonsChanged(added: [.locked], removed: []),
                reading: reading(boundaryAt)
            ))
            return boundaryAt.addingTimeInterval(5)
        case .trackingEnd:
            let observedAt = M3AskFirstLabScenario.workdayEnd.addingTimeInterval(60)
            _ = try service.advance(at: reading(observedAt), topology: .asymmetric, retryDelay: .off)
            return observedAt
        }
    }
}
#endif
