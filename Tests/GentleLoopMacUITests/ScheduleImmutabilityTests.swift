#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("A06 durable authoring guards")
struct ScheduleImmutabilityTests {
    @Test("duplicate IDs throw from public preflight and strict save without changing the plan")
    func malformedDuplicateIDsAreRejected() throws {
        let fixture = try GuardFixture(); defer { fixture.remove() }
        let service = fixture.service(clock: GuardClock(fixture.now))
        let day = TemporalLabScheduleInspectorSample.date
        let before = try service.load(for: day)
        let future = try #require(before.blocks.first { $0.note == "Design review" })
        let duplicate = before.blocks + [future]
        #expect(throws: PlanCommandServiceError.invalidPlan(.duplicateBlockID)) {
            try service.validateEditableMutation(blocks: duplicate, for: day)
        }
        #expect(throws: PlanCommandServiceError.invalidPlan(.duplicateBlockID)) {
            try service.save(blocks: duplicate, for: day, expectedRevision: before.revision, within: fixture.workday(day))
        }
        #expect(try service.load(for: day) == before)
    }

    @Test("old JSON defaults locks to empty; new lock metadata round-trips")
    func backwardCompatiblePlan() throws {
        let plan = SelectedDayPlan(date: .init(year: 2026, month: 9, day: 16), revision: 1,
                                   blocks: [.init(id: UUID(), kind: .focus, startMinute: 630, endMinute: 660, note: "")])
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as? [String: Any])
        object.removeValue(forKey: "immutableBlockIDs")
        let old = try JSONDecoder().decode(SelectedDayPlan.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old == plan); #expect(old.immutableBlockIDs.isEmpty)
    }

    @Test("planned exact start is locked; observing it persists across clock rollback/reopen without repeated writes")
    func startAndRollback() throws {
        let fixture = try GuardFixture(); defer { fixture.remove() }
        let clock = GuardClock(fixture.now)
        let service = fixture.service(clock: clock)
        let day = TemporalLabScheduleInspectorSample.date
        let initial = try service.load(for: day)
        let block = try #require(initial.blocks.first { $0.note == "Design review" })
        var replacement = initial.blocks.filter { $0.id != block.id }
        #expect(throws: Never.self) { try service.validateEditableMutation(blocks: replacement, for: day) }
        clock.set(try SelectedDayPlanTime.instant(on: day, minute: block.startMinute, in: fixture.zone))
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try service.save(blocks: replacement, for: day, expectedRevision: initial.revision, within: fixture.workday(day))
        }
        let locked = try service.load(for: day)
        #expect(locked.immutableBlockIDs.contains(block.id)); #expect(locked.revision == initial.revision)
        let before = try Data(contentsOf: fixture.url)
        _ = try service.load(for: day); _ = try service.load(for: day)
        #expect(try Data(contentsOf: fixture.url) == before, "Repeated observations with no new locks must not save")
        clock.set(fixture.now.addingTimeInterval(-3_600))
        let reopened = try CoreDataM3DataRepository.open(storeURL: fixture.url)
        let store = M3SelectedDayPlanStore(repository: reopened, timeZone: fixture.zone)
        #expect(try store.load(for: day)?.immutableBlockIDs.contains(block.id) == true)
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try service.save(blocks: replacement, for: day, expectedRevision: locked.revision, within: fixture.workday(day))
        }
        // A direct payload replacement cannot drop the monotonic locks either.
        replacement = locked.blocks.map { item in
            item.id == block.id ? .init(id: item.id, kind: item.kind, startMinute: item.startMinute, endMinute: item.endMinute, note: "Tampered") : item
        }
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try store.replace(.init(date: day, revision: locked.revision + 1, blocks: replacement), expectedRevision: locked.revision)
        }
    }

    @Test("early native binding locks atomically; clear history cannot unlock the block or modify opaque configuration")
    func boundAndClearHistory() throws {
        let fixture = try GuardFixture(); defer { fixture.remove() }
        let day = TemporalLabScheduleInspectorSample.date
        let store = M3SelectedDayPlanStore(repository: fixture.repository, timeZone: fixture.zone)
        let plan = try #require(try store.load(for: day))
        let target = try #require(plan.blocks.first { $0.note == "Design review" })
        let originalConfiguration = try fixture.repository.loadSnapshot().runtime?.configuration
        _ = try fixture.repository.transitionActual(.init(operationID: UUID(), at: fixture.now,
                                                          start: .init(executionID: UUID(), kind: .focus, plannedOccurrenceID: target.id)))
        #expect(try store.load(for: day)?.immutableBlockIDs.contains(target.id) == true)
        // Locked before its planned start, this Focus is not "in progress":
        // its end stays as locked as the rest of it.
        let locked = try store.load(for: day)!.blocks
        let longer = locked.map { $0.id == target.id ? SelectedDayPlanBlock(id: $0.id, kind: $0.kind, startMinute: $0.startMinute,
            endMinute: $0.endMinute + 5, note: $0.note, startPolicyOverride: $0.startPolicyOverride,
            askFirstGraceOverride: $0.askFirstGraceOverride) : $0 }
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try fixture.service(clock: GuardClock(fixture.now)).validateEditableMutation(blocks: longer, for: day)
        }
        _ = try fixture.repository.transitionActual(.init(operationID: UUID(), at: fixture.now.addingTimeInterval(60), start: nil))
        let before = try fixture.repository.loadSnapshot()
        let clearAt = fixture.now.addingTimeInterval(120)
        let reading = ClockReading(wallTime: clearAt, continuousTime: .init(scopeID: UUID(), seconds: 120))
        var state = SessionState(activeIntent: nil, automation: .running, completedIntents: [], routineCompletedFocusCount: 0, commandResultsByID: [:])
        state.historyDeletionAt = clearAt
        let session = SessionSnapshot(state: state, lastDurableObservation: reading, greatestTrustedWallTime: clearAt,
                                      processLifecycle: .running, timeZoneIdentifier: "GMT")
        _ = try fixture.repository.updateSession(try JSONEncoder().encode(session), actualIntervals: [],
                                                 expectedRevision: try #require(before.runtime?.sessionRevision),
                                                 deletingActuals: { _ in .historyClear(cutoff: clearAt) })
        let cleared = try fixture.repository.loadSnapshot()
        #expect(cleared.actualIntervals.isEmpty)
        #expect(cleared.runtime?.configuration == originalConfiguration)
        let current = try #require(try store.load(for: day))
        #expect(current.immutableBlockIDs.contains(target.id))
        #expect(current.immutableBlockIDs.contains(TemporalLabScheduleInspectorSample.boundID), "Imported binding evidence is latched before clearing")
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try store.replace(.init(date: day, revision: current.revision + 1, blocks: current.blocks.filter { $0.id != target.id }), expectedRevision: current.revision)
        }
    }

    @Test("strict new block guard rejects current instant and never changes earlier plan")
    func strictCommandBoundary() throws {
        let fixture = try GuardFixture(); defer { fixture.remove() }
        let clock = GuardClock(fixture.now)
        let service = fixture.service(clock: clock)
        let day = TemporalLabScheduleInspectorSample.date
        let before = try service.load(for: day)
        let atNow = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 610, endMinute: 615, note: "")
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try service.save(blocks: before.blocks + [atNow], for: day, expectedRevision: before.revision, within: fixture.workday(day))
        }
        #expect(try service.load(for: day) == before)
    }

    @Test("trusted compatibility clock latches elapsed blocks even after wall-clock rollback")
    func trustedClock() throws {
        let fixture = try GuardFixture(); defer { fixture.remove() }
        let targetTime = fixture.now.addingTimeInterval(25 * 60)
        let reading = ClockReading(wallTime: targetTime, continuousTime: .init(scopeID: UUID(), seconds: 0))
        let session = SessionSnapshot(state: .init(activeIntent: nil, automation: .running, completedIntents: [], routineCompletedFocusCount: 0, commandResultsByID: [:]),
                                      lastDurableObservation: reading, greatestTrustedWallTime: targetTime, processLifecycle: .running, timeZoneIdentifier: "GMT")
        _ = try fixture.repository.updateSession(try JSONEncoder().encode(session), actualIntervals: [], expectedRevision: 0, deletingActuals: { _ in .retention(policy: .forever, through: targetTime) })
        let service = fixture.service(clock: GuardClock(fixture.now.addingTimeInterval(-3_600)))
        let plan = try service.load(for: TemporalLabScheduleInspectorSample.date)
        let block = try #require(plan.blocks.first { $0.note == "Design review" })
        #expect(plan.immutableBlockIDs.contains(block.id))
    }
}

private struct GuardFixture {
    let root = URL(fileURLWithPath: "/private/tmp/gentle-loop-a06-guard-\(UUID())")
    let repository: CoreDataM3DataRepository
    let zone = TemporalLabScheduleInspectorSample.zone
    let now = TemporalLabScheduleInspectorSample.now
    var url: URL { root.appending(path: "store.sqlite") }
    init() throws {
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "store.sqlite"))
        try repository.install(TemporalLabScheduleInspectorSample.make(identity: UUID(), persistedCalendar: true))
    }
    func service(clock: GuardClock) -> PlanCommandService {
        PlanCommandService(store: M3SelectedDayPlanStore(repository: repository, timeZone: zone, observationClock: clock.read),
                           workdayProvider: TemporalLabScheduleInspectorSample.Workdays(),
                           editPolicy: .unstarted(now: clock.read, timeZoneIdentifier: zone.identifier))
    }
    func workday(_ day: SelectedDayPlanDate) throws -> SelectedDayPlanWorkday { try TemporalLabScheduleInspectorSample.Workdays().workday(for: day) }
    func remove() { try? FileManager.default.removeItem(at: root) }
}
private final class GuardClock: @unchecked Sendable {
    let lock = NSLock()
    var value: Date
    init(_ value: Date) { self.value = value }
    func read() -> Date { lock.withLock { value } }
    func set(_ value: Date) { lock.withLock { self.value = value } }
}
#endif
