#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("First scheduled calendar recovery", .serialized) @MainActor
struct M3FirstPlanningRecoveryTests {
    private func calendar() throws -> NativeSessionFixture {
        let f = try NativeSessionFixture(startMinute: 600, plan: false)
        let reading = f.clock.read()
        let state = SessionState(activeIntent: nil, automation: .running, completedIntents: [],
                                 routineCompletedFocusCount: 0, commandResultsByID: [:])
        try M3SessionSnapshotStore(repository: f.repository).save(.init(
            state: state, lastDurableObservation: reading, greatestTrustedWallTime: reading.wallTime,
            processLifecycle: .orderlyShutdown, timeZoneIdentifier: f.zone.identifier))
        return f
    }

    private func open(_ f: NativeSessionFixture) throws -> M3IsolatedLegacyHandover {
        try .open(executor: f.admission, source: f.repository, at: f.clock.read(), readClock: { f.clock.read() })
    }

    private func recover(_ f: NativeSessionFixture) throws -> Bool {
        try f.scope.withPlanningGate {
            try M3IsolatedLegacyHandover.prepareFirstPlanningRecovery(executor: f.admission, source: f.repository)
        }
    }

    @Test("Crossing into a Rest before the first receipt preserves the editable calendar and permits a new run",
          arguments: [false, true])
    func firstRestBoundary(interruptedRetirement: Bool) throws {
        let f = try calendar()
        defer { f.close() }
        let plans = f.planService()
        _ = try plans.save(blocks: [.init(id: UUID(), kind: .rest, startMinute: 601, endMinute: 611, note: "break")],
                           for: f.first, expectedRevision: 0, within: plans.workday(for: f.first))
        let original = try f.repository.loadSnapshot()
        let bytes = try f.bytes()
        let provisional = try open(f)
        let priorID = try #require(provisional.repository.rootAdmission?.stamp.rootID)
        f.clock.now.addTimeInterval(60)
        f.clock.seconds += 60
        #expect(throws: M3FollowingWorkdayCoordinator.RestInProgress.self) { _ = try provisional.owner.beginScheduledCalendar() }
        #expect(try provisional.repository.loadSnapshot().actionReceipts.isEmpty)
        try provisional.shutdown()

        if interruptedRetirement {
            // Crash after the first atomic rename, before the directory itself was archived.
            let root = try #require(provisional.repository.rootAdmission?.rootURL)
            try FileManager.default.moveItem(at: f.scope.directory.appending(path: "native-link-" + f.first.storageKey + ".json"),
                to: root.appending(path: "retiring-planning-seed.json"))
        }
        #expect(try recover(f))
        #expect(try recover(f))
        #expect(try M3IsolatedLegacyHandover.latest(executor: f.admission, source: f.repository) == nil)
        #expect(try f.repository.loadSnapshot() == original)
        #expect(try f.bytes() == bytes)
        let archive = f.scope.directory.appending(path: "retired-planning-seed-" + priorID.uuidString)
        #expect(FileManager.default.fileExists(atPath: archive.appending(path: M3DataBootstrap.storeFilename).path))
        #expect(FileManager.default.fileExists(atPath: archive.appending(path: "retiring-planning-seed.json").path))

        _ = try plans.save(blocks: [.init(id: UUID(), kind: .focus, startMinute: 620, endMinute: 645, note: "replanned")],
                           for: f.first, expectedRevision: 1, within: plans.workday(for: f.first))
        let edited = try f.repository.loadSnapshot()
        let next = try open(f)
        #expect(next.repository.rootAdmission?.stamp.rootID != priorID)
        let publication = try next.owner.beginScheduledCalendar()
        #expect(publication.receipt != nil)
        #expect(publication.snapshot.plannedOccurrences == edited.plannedOccurrences)
        try next.shutdown()
        #expect(try !recover(f))
    }

    @Test("A receipt-free first seed recorded with a version 1 link is still archived for planning")
    func versionOneSeed() throws {
        let f = try calendar()
        defer { f.close() }
        let provisional = try open(f)
        let priorID = try #require(provisional.repository.rootAdmission?.stamp.rootID)
        try provisional.shutdown()
        // As builds before same-day runs wrote it: the whole calendar's digest, no run number.
        let url = f.scope.directory.appending(path: "native-link-" + f.first.storageKey + ".json")
        let current = try M3NativeWire.decode(M3IsolatedLegacyHandover.Link.self, Data(contentsOf: url))
        try M3NativeWire.encode(M3IsolatedLegacyHandover.Link(version: 1, day: current.day, source: current.source,
            destination: current.destination, sourceDigest: M3NativeWire.digest(f.repository.loadSnapshot()),
            seedDigest: current.seedDigest)).write(to: url, options: .atomic)
        #expect(try M3IsolatedLegacyHandover.latest(executor: f.admission, source: f.repository)?.status == .unstarted)
        #expect(try recover(f))
        #expect(try M3IsolatedLegacyHandover.latest(executor: f.admission, source: f.repository) == nil)
        #expect(FileManager.default.fileExists(atPath: f.scope.directory
            .appending(path: "retired-planning-seed-" + priorID.uuidString).path))
    }

    @Test("A later seed cannot reopen a calendar with an earlier committed day")
    func afterCommittedDay() throws {
        let f = try calendar()
        defer { f.close() }
        let first = try open(f)
        _ = try first.owner.beginScheduledCalendar()
        f.clock.now.addTimeInterval(1)
        f.clock.seconds += 1
        _ = try first.owner.cleanClose()
        try first.shutdown()
        f.clock.seconds += f.midnight.timeIntervalSince(f.clock.now)
        f.clock.now = f.midnight
        let next = try open(f)
        try next.shutdown()
        #expect(try !recover(f))
        #expect(try M3IsolatedLegacyHandover.latest(executor: f.admission, source: f.repository)?.status == .unstarted)
    }

    @Test("A live lease, another SDK attachment, or a modified calendar prevents retirement")
    func busyAndEdited() throws {
        let f = try calendar()
        defer { f.close() }
        let provisional = try open(f)
        #expect(throws: M3IsolatedHandoverError.alreadyOpen) { _ = try recover(f) }
        let destination = provisional.repository.storeURL
        try provisional.shutdown()
        let admission = try #require(try StorageRootAdmission.join(at: destination.deletingLastPathComponent(), role: .command))
        let peer = try CoreDataM3DataRepository.open(storeURL: destination, admission: admission)
        #expect(throws: StorageRootAdmissionError.busy) { _ = try recover(f) }
        try peer.shutdown()
        try admission.close()
        let plans = f.planService()
        _ = try plans.save(blocks: [.init(id: UUID(), kind: .focus, startMinute: 700, endMinute: 745, note: "edited")],
                           for: f.second, expectedRevision: 0, within: plans.workday(for: f.second))
        #expect(throws: M3IsolatedHandoverError.invalidPredecessor) { _ = try recover(f) }
        #expect(try M3IsolatedLegacyHandover.latest(executor: f.admission, source: f.repository)?.status == .unstarted)
    }

    @Test("Missing links and modified provisional day data are never accepted as unused calendars", arguments: [false, true])
    func incompleteOrModifiedDay(missingLink: Bool) throws {
        let f = try calendar()
        defer { f.close() }
        let provisional = try open(f)
        let root = provisional.repository.storeURL.deletingLastPathComponent()
        if !missingLink {
            let plans = NativeSessionFixture.service(provisional.repository, zone: f.zone, authoredAt: f.authoredAt)
            _ = try plans.save(blocks: [.init(id: UUID(), kind: .rest, startMinute: 720, endMinute: 725, note: "changed")],
                               for: f.second, expectedRevision: 0, within: plans.workday(for: f.second))
        }
        try provisional.shutdown()
        if missingLink {
            try FileManager.default.moveItem(at: f.scope.directory.appending(path: "native-link-" + f.first.storageKey + ".json"),
                                              to: f.scope.directory.appending(path: "unrelated.json"))
        }
        #expect(throws: M3IsolatedHandoverError.invalidPredecessor) { _ = try recover(f) }
        #expect(FileManager.default.fileExists(atPath: root.path))
    }
}
#endif
