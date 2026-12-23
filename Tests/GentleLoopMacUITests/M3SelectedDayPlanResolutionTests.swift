#if DEBUG
import Foundation
import SQLite3
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("B01 selected-day resolution transactions")
struct M3SelectedDayPlanResolutionTests {
    @Test("command and adapter return the exact committed revision evidence")
    func exactCommittedPlan() throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let committed = try f.service.save(blocks: f.blocks, for: f.day, expectedRevision: 0, within: f.workday)
        let stored = try #require(try f.store.load(for: f.day))
        #expect(committed == stored)
        #expect(committed.revision == 1)
        #expect(committed.resolutionEvidence == .init(anchorTimeZoneIdentifier: f.zone.identifier,
                                                     timeZoneDatabaseVersion: TimeZone.timeZoneDataVersion))
        let rows = try f.repository.loadSnapshot().plannedOccurrences
        #expect(Set(rows.map(\.occurrenceID)) == Set(f.blocks.map(\.id)))
        #expect(rows.allSatisfy { $0.planRevision == committed.revision && $0.anchorTimeZoneIdentifier == f.zone.identifier })
        for row in rows {
            let block = try #require(committed.blocks.first { $0.id == row.occurrenceID })
            #expect(row.startsAt == (try SelectedDayPlanTime.instant(on: f.day, minute: block.startMinute, in: f.zone)))
            #expect(row.endsAt == (try SelectedDayPlanTime.instant(on: f.day, minute: block.endMinute, in: f.zone)))
        }
        let next = nextPlan(committed, blocks: changingNote(committed.blocks, at: 1))
        let adapterResult = try f.store.replace(next, expectedRevision: committed.revision)
        #expect(adapterResult == (try f.store.load(for: f.day)))
        #expect(adapterResult.resolutionEvidence == committed.resolutionEvidence)
    }

    @Test("absent browsing and no-op do not create evidence; persisted legacy empty remains distinct")
    func emptyPresence() throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let absent = try f.repository.loadSnapshot()
        #expect(try f.store.load(for: f.day) == nil)
        #expect(try f.service.load(for: f.day) == .empty(for: f.day))
        let noOp = try f.service.save(blocks: [], for: f.day, expectedRevision: 0, within: f.workday)
        #expect(noOp == .empty(for: f.day))
        #expect(noOp.resolutionEvidence == nil)
        #expect(try f.repository.loadSnapshot() == absent)

        let capturedAbsent = try f.context(revision: 0)
        let differentDay = SelectedDayPlanDate(year: 2026, month: 9, day: 17)
        #expect(throws: M3SelectedDayResolutionError.staleContext) {
            try f.repository.replacePlanDocument(.init(proposedPlan: .init(date: differentDay, revision: 1, blocks: f.blocks),
                                                       expectedContext: capturedAbsent), validating: { _ in })
        }
        #expect(try f.repository.loadSnapshot() == absent)
        let legacy = SelectedDayPlan.empty(for: f.day)
        try f.repository.install(copySnapshot(absent, documents: [try document(legacy)]))
        let existing = try f.repository.loadSnapshot()
        #expect(try f.store.replace(legacy, expectedRevision: 0) == legacy)
        #expect(try f.repository.loadSnapshot() == existing)
        #expect(throws: M3SelectedDayResolutionError.staleContext) {
            try f.repository.replacePlanDocument(.init(proposedPlan: legacy, expectedContext: capturedAbsent), validating: { _ in })
        }
        #expect(throws: M3SelectedDayResolutionError.contextUnavailable) {
            try f.store.replace(.init(date: f.day, revision: 1, blocks: f.blocks), expectedRevision: 0)
        }
        #expect(try f.repository.loadSnapshot() == existing)
    }

    @Test("deleting the final block retains anchor evidence and permits a later new identity")
    func deleteLastAndReadd() throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let first = try f.service.save(blocks: [f.blocks[0]], for: f.day, expectedRevision: 0, within: f.workday)
        let deletion = try f.service.delete(first.blocks[0], for: f.day, expectedRevision: first.revision, within: f.workday)
        #expect(deletion.plan.blocks.isEmpty)
        #expect(deletion.plan.resolutionEvidence == first.resolutionEvidence)
        #expect(deletion.plan.tombstonedBlockIDs == [first.blocks[0].id])
        #expect(try f.repository.loadSnapshot().plannedOccurrences.isEmpty)
        let traveled = FutureWorkdayService(repository: f.repository, timeZone: try #require(TimeZone(identifier: "Asia/Tokyo")))
        #expect(try traveled.anchorTimeZone() == f.zone)
        let newBlock = SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 660, endMinute: 690, note: "After empty")
        let readded = try f.service.save(blocks: [newBlock], for: f.day, expectedRevision: deletion.plan.revision, within: f.workday)
        #expect(readded.revision == deletion.plan.revision + 1)
        #expect(readded.resolutionEvidence == first.resolutionEvidence)
        #expect(readded.tombstonedBlockIDs == deletion.plan.tombstonedBlockIDs)
        #expect(try f.repository.loadSnapshot().plannedOccurrences.map(\.occurrenceID) == [newBlock.id])
    }

    @Test("note edit and Tokyo travel preserve persisted UTC and IDs across reopening")
    func travelAndReopen() throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let first = try f.service.save(blocks: f.blocks, for: f.day, expectedRevision: 0, within: f.workday)
        let initialRows = try f.repository.loadSnapshot().plannedOccurrences
        let edited = try f.service.save(blocks: changingNote(first.blocks, at: 1), for: f.day,
                                       expectedRevision: first.revision, within: f.workday)
        #expect(edited.resolutionEvidence == first.resolutionEvidence)
        let editedRows = try f.repository.loadSnapshot().plannedOccurrences
        for initial in initialRows {
            let row = try #require(editedRows.first { $0.occurrenceID == initial.occurrenceID })
            #expect(row.startsAt == initial.startsAt)
            #expect(row.endsAt == initial.endsAt)
            #expect(row.anchorTimeZoneIdentifier == initial.anchorTimeZoneIdentifier)
            #expect(row.planRevision == edited.revision)
        }
        let before = try f.repository.loadSnapshot()
        try f.repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(storeURL: f.url)
        defer { try? reopened.shutdown() }
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let traveled = M3SelectedDayPlanStore(repository: reopened, timeZone: tokyo)
        #expect(try traveled.load(for: f.day) == edited)
        #expect(try FutureWorkdayService(repository: reopened, timeZone: tokyo).anchorTimeZone() == f.zone)
        #expect(try traveled.replace(edited, expectedRevision: edited.revision) == edited)
        #expect(try reopened.loadSnapshot() == before)
        #expect(throws: SelectedDayPlanAuthorityError.anchorMismatch) {
            try traveled.replace(nextPlan(edited, blocks: changingNote(edited.blocks, at: 0)), expectedRevision: edited.revision)
        }
        #expect(try reopened.loadSnapshot() == before)
    }

    @Test("same wall input in independent named-anchor stores resolves different instants")
    func independentNamedZones() throws {
        let vancouver = try ResolutionFixture(); defer { vancouver.remove() }
        let tokyo = try ResolutionFixture(zoneIdentifier: "Asia/Tokyo"); defer { tokyo.remove() }
        _ = try vancouver.service.save(blocks: vancouver.blocks, for: vancouver.day, expectedRevision: 0, within: vancouver.workday)
        _ = try tokyo.service.save(blocks: vancouver.blocks, for: tokyo.day, expectedRevision: 0, within: tokyo.workday)
        let west = try #require(try vancouver.repository.loadSnapshot().plannedOccurrences.first)
        let east = try #require(try tokyo.repository.loadSnapshot().plannedOccurrences.first { $0.occurrenceID == west.occurrenceID })
        #expect(west.startsAt != east.startsAt)
        #expect(west.endsAt != east.endsAt)
        #expect(west.anchorTimeZoneIdentifier == "America/Vancouver")
        #expect(east.anchorTimeZoneIdentifier == "Asia/Tokyo")
    }

    @Test("stale revision and captured anchor reject without touching a concurrent winner")
    func staleRevisionAndAnchor() throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let context = try f.context(revision: 0)
        let proposed = SelectedDayPlan(date: f.day, revision: 1, blocks: f.blocks)
        let winner = try f.store.replace(proposed, expectedRevision: 0)
        let before = try f.repository.loadSnapshot()
        #expect(throws: SelectedDayPlanStoreError.staleRevision(expected: 0, actual: 1)) {
            try f.repository.replacePlanDocument(.init(proposedPlan: proposed, expectedContext: context), validating: { _ in })
        }
        let wrongAnchor = try f.repository.selectedDayResolutionContext(for: f.day, expectedRevision: winner.revision,
                                                                        timeZone: #require(TimeZone(identifier: "Asia/Tokyo")))
        #expect(throws: M3SelectedDayResolutionError.staleContext) {
            try f.repository.replacePlanDocument(.init(proposedPlan: nextPlan(winner, blocks: changingNote(winner.blocks, at: 1)),
                                                       expectedContext: wrongAnchor), validating: { _ in })
        }
        #expect(try f.repository.loadSnapshot() == before)
    }

    @Test("configuration bytes, revision and anchor are captured CAS authority", arguments: ["bytes", "revision", "anchor"])
    func changedConfiguration(change: String) throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let context = try f.context(revision: 0)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let changed: Data
        switch change {
        case "revision": changed = try encoder.encode(f.configuration(revision: 1))
        case "anchor": changed = try encoder.encode(f.configuration(zone: "Asia/Tokyo"))
        default: changed = try encoder.encode(f.configuration())
        }
        #expect(changed != context.configuration)
        try f.repository.updateConfiguration(changed, validating: { _, _ in })
        let before = try f.repository.loadSnapshot()
        #expect(throws: M3SelectedDayResolutionError.staleContext) {
            try f.repository.replacePlanDocument(.init(proposedPlan: .init(date: f.day, revision: 1, blocks: f.blocks),
                                                       expectedContext: context), validating: { _ in })
        }
        #expect(try f.repository.loadSnapshot() == before)
    }

    @Test("unavailable database and a provider change after capture reject without writes")
    func unavailableAndChangedDatabase() throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let proposed = SelectedDayPlan(date: f.day, revision: 1, blocks: f.blocks)
        let before = try f.repository.loadSnapshot()
        let unavailable = M3SelectedDayResolutionDatabase.testing { nil }
        let unavailableContext = try f.context(revision: 0, database: unavailable)
        #expect(throws: M3SelectedDayResolutionError.databaseUnavailable) {
            try f.repository.replacePlanDocument(.init(proposedPlan: proposed, expectedContext: unavailableContext),
                                                  database: unavailable, validating: { _ in })
        }
        let probe = ResolutionVersionProbe([TimeZone.timeZoneDataVersion, "future-fixture-database"])
        let changing = M3SelectedDayResolutionDatabase.testing { probe.read() }
        let captured = try f.context(revision: 0, database: changing)
        #expect(throws: M3SelectedDayResolutionError.staleContext) {
            try f.repository.replacePlanDocument(.init(proposedPlan: proposed, expectedContext: captured),
                                                  database: changing, validating: { _ in })
        }
        #expect(try f.repository.loadSnapshot() == before)
    }

    @Test("database loss or change after the mutation body rolls back plan rows, reminder and Actual", arguments: [false, true])
    func databaseChangesAfterWrites(becomesUnavailable: Bool) throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let plan = try f.service.save(blocks: f.blocks, for: f.day, expectedRevision: 0, within: f.workday)
        try f.installCompanions(for: plan)
        let before = try f.repository.loadSnapshot()
        #expect(!before.actualIntervals.isEmpty)
        #expect(!before.reminderDocuments.isEmpty)
        let system = TimeZone.timeZoneDataVersion
        // Capture, pre-resolve and pre-write agree; the final guard observes
        // the change only after the plan/occurrence/reminder body has executed.
        let probe = ResolutionVersionProbe([system, system, system, becomesUnavailable ? nil : "changed-after-body"])
        let database = M3SelectedDayResolutionDatabase.testing { probe.read() }
        let captured = try f.context(revision: plan.revision, database: database)
        let command = M3SelectedDayPlanReplacement(proposedPlan: nextPlan(plan, blocks: changingNote(plan.blocks, at: 1)),
                                                  expectedContext: captured)
        if becomesUnavailable {
            #expect(throws: M3SelectedDayResolutionError.databaseUnavailable) {
                try f.repository.replacePlanDocument(command, database: database, validating: { _ in })
            }
        } else {
            #expect(throws: M3SelectedDayResolutionError.staleContext) {
                try f.repository.replacePlanDocument(command, database: database, validating: { _ in })
            }
        }
        #expect(probe.readCount == 4)
        #expect(try f.repository.loadSnapshot() == before)
    }

    @Test("same-revision lock writes roll back when the database changes after validation", arguments: [false, true])
    func sameRevisionLockDatabaseChanges(becomesUnavailable: Bool) throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let plan = try f.service.save(blocks: f.blocks, for: f.day, expectedRevision: 0, within: f.workday)
        try f.installCompanions(for: plan)
        let before = try f.repository.loadSnapshot()
        let proposed = SelectedDayPlan(date: plan.date, revision: plan.revision, blocks: plan.blocks,
                                      tombstonedBlockIDs: plan.tombstonedBlockIDs,
                                      immutableBlockIDs: [plan.blocks[0].id], resolutionEvidence: plan.resolutionEvidence)
        let system = TimeZone.timeZoneDataVersion
        // Capture and projection validation agree. The last observation occurs
        // after the same-revision immutable-ID payload has entered the context.
        let probe = ResolutionVersionProbe([system, system, becomesUnavailable ? nil : "changed-after-lock-write"])
        let database = M3SelectedDayResolutionDatabase.testing { probe.read() }
        let captured = try f.context(revision: plan.revision, database: database)
        #expect(throws: M3SelectedDayResolutionError.staleContext) {
            try f.repository.replacePlanDocument(.init(proposedPlan: proposed, expectedContext: captured),
                                                  database: database, validating: { _ in })
        }
        #expect(probe.readCount == 3)
        #expect(try f.repository.loadSnapshot() == before)
    }

    @Test("legacy no-op remains permitted when database observations are consistently unavailable")
    func legacyUnavailableDatabaseNoOp() throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let legacy = SelectedDayPlan(date: f.day, revision: 1, blocks: f.blocks)
        try f.installLegacy(legacy)
        let before = try f.repository.loadSnapshot()
        var store = f.store
        store.resolutionDatabase = .testing { nil }
        #expect(try store.replace(legacy, expectedRevision: legacy.revision) == legacy)
        #expect(try f.repository.loadSnapshot() == before)
    }

    @Test("real command writes reject a duplicate occurrence ID on another date atomically")
    func crossDateDuplicateIdentity() throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let first = try f.service.save(blocks: f.blocks, for: f.day, expectedRevision: 0, within: f.workday)
        try f.installCompanions(for: first)
        let before = try f.repository.loadSnapshot()
        let nextDay = SelectedDayPlanDate(year: 2026, month: 9, day: 17)
        let duplicate = SelectedDayPlanBlock(id: first.blocks[0].id, kind: .rest,
                                            startMinute: 660, endMinute: 690, note: "Duplicate on another date")
        #expect(throws: M3DataRepositoryError.duplicatePlannedOccurrenceID) {
            try f.service.save(blocks: [duplicate], for: nextDay, expectedRevision: 0, within: f.workday)
        }
        #expect(try f.store.load(for: nextDay) == nil)
        #expect(try f.repository.loadSnapshot() == before)
    }

    @Test("new anchored command rejects an absolute overlap with another legacy civil date")
    func crossDateAbsoluteOverlap() throws {
        let f = try ResolutionFixture(zoneIdentifier: "Asia/Tokyo"); defer { f.remove() }
        let vancouver = try #require(TimeZone(identifier: "America/Vancouver"))
        let oldBlock = SelectedDayPlanBlock(id: UUID(), kind: .focus,
                                           startMinute: 1_020, endMinute: 1_050, note: "Legacy Vancouver afternoon")
        let legacy = SelectedDayPlan(date: f.day, revision: 1, blocks: [oldBlock])
        try f.installLegacy(legacy, occurrenceZone: vancouver)
        let before = try f.repository.loadSnapshot()
        let nextDay = SelectedDayPlanDate(year: 2026, month: 9, day: 17)
        let proposed = SelectedDayPlanBlock(id: UUID(), kind: .rest,
                                           startMinute: 540, endMinute: 570, note: "Tokyo morning")
        let oldRow = try #require(before.plannedOccurrences.first)
        #expect(oldRow.startsAt == (try SelectedDayPlanTime.instant(on: nextDay, minute: proposed.startMinute, in: f.zone)))
        #expect(oldRow.endsAt == (try SelectedDayPlanTime.instant(on: nextDay, minute: proposed.endMinute, in: f.zone)))
        #expect(throws: M3DataRepositoryError.plannedOverlap) {
            try f.service.save(blocks: [proposed], for: nextDay, expectedRevision: 0, within: f.workday)
        }
        #expect(try f.store.load(for: nextDay) == nil)
        #expect(try f.repository.loadSnapshot() == before)
    }

    @Test("same-revision evidence injection and an unearned revision increment are rejected")
    func evidenceAndRevisionForgery() throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let legacy = SelectedDayPlan(date: f.day, revision: 1, blocks: f.blocks)
        try f.installLegacy(legacy)
        let before = try f.repository.loadSnapshot()
        let injected = SelectedDayPlan(date: f.day, revision: legacy.revision, blocks: legacy.blocks,
                                       resolutionEvidence: .init(anchorTimeZoneIdentifier: f.zone.identifier,
                                                                 timeZoneDatabaseVersion: TimeZone.timeZoneDataVersion))
        #expect(throws: M3SelectedDayResolutionError.evidenceMutation) {
            try f.store.replace(injected, expectedRevision: legacy.revision)
        }
        let skipped = SelectedDayPlan(date: f.day, revision: legacy.revision + 2, blocks: changingNote(legacy.blocks, at: 1))
        #expect(throws: M3SelectedDayResolutionError.invalidRevision) {
            try f.store.replace(skipped, expectedRevision: legacy.revision)
        }
        #expect(try f.repository.loadSnapshot() == before)
    }

    @Test("legacy nonempty adoption certifies only the new revision after exact projection agreement")
    func legacyAdoption() throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let legacy = SelectedDayPlan(date: f.day, revision: 7, blocks: f.blocks)
        try f.installLegacy(legacy)
        let before = try f.repository.loadSnapshot()
        #expect(try f.store.replace(legacy, expectedRevision: legacy.revision) == legacy)
        #expect(try f.repository.loadSnapshot() == before)
        let adopted = try f.store.replace(nextPlan(legacy, blocks: changingNote(legacy.blocks, at: 1)), expectedRevision: legacy.revision)
        #expect(adopted.revision == 8)
        #expect(adopted.resolutionEvidence?.timeZoneDatabaseVersion == TimeZone.timeZoneDataVersion)
        #expect(adopted.resolutionEvidence?.anchorTimeZoneIdentifier == f.zone.identifier)
        #expect(try JSONDecoder().decode(SelectedDayPlan.self, from: #require(before.planDocuments.first).payload).resolutionEvidence == nil)
        for original in before.plannedOccurrences {
            let resolved = try #require(try f.repository.loadSnapshot().plannedOccurrences.first { $0.occurrenceID == original.occurrenceID })
            #expect(resolved.startsAt == original.startsAt)
            #expect(resolved.endsAt == original.endsAt)
        }
    }

    @Test("legacy occurrence anchor cannot be adopted as a different tracking anchor")
    func legacyAnchorConflict() throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let legacy = SelectedDayPlan(date: f.day, revision: 1, blocks: f.blocks)
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        try f.installLegacy(legacy, occurrenceZone: tokyo)
        let before = try f.repository.loadSnapshot()
        #expect(throws: M3SelectedDayResolutionError.contextUnavailable) {
            try f.store.replace(nextPlan(legacy, blocks: changingNote(legacy.blocks, at: 1)), expectedRevision: legacy.revision)
        }
        #expect(try f.repository.loadSnapshot() == before)
    }

    @Test("strict history/install validation rejects each broken legacy projection without mutation",
          arguments: ["id", "revision", "kind", "start", "missing", "duplicate"])
    func invalidLegacyProjection(change: String) throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let legacy = SelectedDayPlan(date: f.day, revision: 1, blocks: f.blocks)
        try f.installLegacy(legacy)
        let before = try f.repository.loadSnapshot()
        let original = try #require(before.plannedOccurrences.first)
        var rows = before.plannedOccurrences.filter { $0.occurrenceID != original.occurrenceID }
        if change != "missing" {
            rows.append(.init(occurrenceID: change == "id" ? UUID() : original.occurrenceID,
                              dateKey: original.dateKey, planRevision: change == "revision" ? 2 : original.planRevision,
                              kind: change == "kind" ? (original.kind == .focus ? .rest : .focus) : original.kind,
                              startsAt: change == "start" ? original.startsAt.addingTimeInterval(1) : original.startsAt,
                              endsAt: original.endsAt, anchorTimeZoneIdentifier: original.anchorTimeZoneIdentifier))
        }
        if change == "duplicate" { rows.append(original) }
        let malformed = copySnapshot(before, occurrences: rows)
        #expect(throws: (any Error).self) { try CoreDataM3DataRepository.validateHistorySnapshot(malformed) }
        #expect(throws: (any Error).self) { try f.repository.install(malformed) }
        #expect(try f.repository.loadSnapshot() == before)
    }

    @Test("supported evidence installs while foreign database and unsupported wire fail closed")
    func strictEvidenceValidation() throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let plan = try f.service.save(blocks: f.blocks, for: f.day, expectedRevision: 0, within: f.workday)
        let supported = try f.repository.loadSnapshot()
        try CoreDataM3DataRepository.validateHistorySnapshot(supported)
        let target = try ResolutionFixture(); defer { target.remove() }
        try target.repository.install(supported)
        #expect(try target.repository.loadSnapshot() == supported)
        let before = try target.repository.loadSnapshot()

        let foreignPlan = SelectedDayPlan(date: plan.date, revision: plan.revision, blocks: plan.blocks,
                                           resolutionEvidence: .init(anchorTimeZoneIdentifier: f.zone.identifier,
                                                                     timeZoneDatabaseVersion: "foreign-database-fixture"))
        let foreign = copySnapshot(supported, documents: [try document(foreignPlan)])
        let historical = M3SelectedDayResolutionError.historicalDatabase(recorded: "foreign-database-fixture",
                                                                        current: TimeZone.timeZoneDataVersion)
        #expect(throws: historical) { try CoreDataM3DataRepository.validateHistorySnapshot(foreign) }
        #expect(throws: historical) { try target.repository.install(foreign) }
        #expect(try target.repository.loadSnapshot() == before)

        let supportedDocument = try #require(supported.planDocuments.first)
        for key in ["version", "unrecognizedField"] {
            var object = try #require(JSONSerialization.jsonObject(with: supportedDocument.payload) as? [String: Any])
            var evidence = try #require(object["resolutionEvidence"] as? [String: Any])
            evidence[key] = key == "version" ? 999 : 1
            object["resolutionEvidence"] = evidence
            let payload = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            let unsupported = copySnapshot(supported, documents: [.init(dateKey: plan.date.storageKey, payload: payload)])
            #expect(throws: M3DataRepositoryError.invalidTypedPayload) { try CoreDataM3DataRepository.validateHistorySnapshot(unsupported) }
            #expect(throws: M3DataRepositoryError.invalidTypedPayload) { try target.repository.install(unsupported) }
            #expect(try target.repository.loadSnapshot() == before)
        }
    }

    @Test("normal reopen refuses on-disk foreign database evidence and preserves every source file")
    func foreignDatabaseReopenPreservesSource() throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let plan = try f.service.save(blocks: f.blocks, for: f.day, expectedRevision: 0, within: f.workday)
        let snapshot = try f.repository.loadSnapshot()
        let original = try #require(snapshot.planDocuments.first)
        try f.repository.shutdown()
        var object = try #require(JSONSerialization.jsonObject(with: original.payload) as? [String: Any])
        var evidence = try #require(object["resolutionEvidence"] as? [String: Any])
        let historicalVersion = TimeZone.timeZoneDataVersion + "-b01-foreign-fixture"
        evidence["timeZoneDatabaseVersion"] = historicalVersion
        object["resolutionEvidence"] = evidence
        let foreignPayload = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted])
        // Only this new, detached synthetic store is altered. The production
        // installer correctly refuses this input, so SQLite supplies the old
        // on-disk condition which normal open must independently reject.
        try f.overwriteDetachedPlanPayload(foreignPayload)
        try Data("unrelated owned test evidence".utf8).write(to: f.root.appending(path: "b01-source-evidence"))
        let source = try f.sourceFiles()
        #expect(source[f.url.lastPathComponent] != nil)
        #expect(try JSONDecoder().decode(SelectedDayPlan.self, from: foreignPayload).resolutionEvidence?.timeZoneDatabaseVersion == historicalVersion)
        #expect(plan.resolutionEvidence?.timeZoneDatabaseVersion == TimeZone.timeZoneDataVersion)
        let expected = M3SelectedDayResolutionError.historicalDatabase(recorded: historicalVersion,
                                                                        current: TimeZone.timeZoneDataVersion)
        for _ in 0..<2 {
            #expect(throws: expected) { try CoreDataM3DataRepository.open(storeURL: f.url) }
            #expect(try f.sourceFiles() == source, "failed normal open must not rewrite, replace or quarantine any source bytes")
        }
    }

    @Test("immutable observation preserves resolution evidence and rejects a bound block rewrite atomically")
    func locksPreserveEvidence() throws {
        let f = try ResolutionFixture(); defer { f.remove() }
        let plan = try f.service.save(blocks: f.blocks, for: f.day, expectedRevision: 0, within: f.workday)
        try f.installCompanions(for: plan)
        let rows = try f.repository.loadSnapshot().plannedOccurrences
        let first = try #require(rows.first { $0.occurrenceID == plan.blocks[0].id })
        let observing = M3SelectedDayPlanStore(repository: f.repository, timeZone: f.zone, observationClock: { first.startsAt })
        let locked = try #require(try observing.load(for: f.day))
        #expect(locked.revision == plan.revision)
        #expect(locked.resolutionEvidence == plan.resolutionEvidence)
        #expect(locked.immutableBlockIDs.contains(first.occurrenceID))
        #expect(try f.repository.loadSnapshot().plannedOccurrences == rows)
        let before = try f.repository.loadSnapshot()
        #expect(try observing.load(for: f.day) == locked)
        #expect(try f.repository.loadSnapshot() == before)
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try f.store.replace(nextPlan(locked, blocks: changingNote(locked.blocks, at: 0)), expectedRevision: locked.revision)
        }
        #expect(try f.repository.loadSnapshot() == before)
    }
}

private struct ResolutionFixture {
    let root: URL
    let repository: CoreDataM3DataRepository
    let zone: TimeZone
    let identity = UUID()
    let day = SelectedDayPlanDate(year: 2026, month: 9, day: 16)
    let workday = SelectedDayPlanWorkday(isEnabled: true, startMinute: 540, endMinute: 1_080)
    let blocks = [
        SelectedDayPlanBlock(id: UUID(), kind: .focus, startMinute: 570, endMinute: 600, note: "Focus"),
        SelectedDayPlanBlock(id: UUID(), kind: .rest, startMinute: 600, endMinute: 630, note: "Rest")
    ]
    let rules: [WorkdayRule]
    var url: URL { root.appending(path: "store.sqlite") }
    var store: M3SelectedDayPlanStore { .init(repository: repository, timeZone: zone) }
    var service: PlanCommandService {
        .init(store: store, workdayProvider: ConfigurationSelectedDayPlanWorkdayProvider(
            configurationStore: M3GentleLoopConfigurationStore(repository: repository)))
    }

    init(zoneIdentifier: String = "America/Vancouver") throws {
        root = URL(fileURLWithPath: "/private/tmp/gentle-loop-b01-resolution-\(UUID())")
        zone = try #require(TimeZone(identifier: zoneIdentifier))
        rules = Weekday.allCases.map {
            .init(id: UUID(), revision: 0, weekday: $0, enabled: true,
                  localStartTime: .init(hour: 9, minute: 0), localEndTime: .init(hour: 18, minute: 0))
        }
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "store.sqlite"))
        try repository.install(.init(plannedOccurrences: [], actualIntervals: [],
            runtime: .init(deviceID: identity, configuration: try JSONEncoder().encode(configuration()),
                           session: nil, onboarding: nil, activeExecutionID: nil), quarantine: [],
            deviceIdentities: [.init(deviceID: identity, createdAt: Date(timeIntervalSince1970: 1))]))
    }

    func configuration(revision: Int = 0, zone identifier: String? = nil) -> GentleLoopConfiguration {
        .init(revision: revision, workdayRules: rules, routineCadence: .recommended, scheduleRules: [],
              workdayCalendar: .init(anchorTimeZoneIdentifier: identifier ?? zone.identifier, baselineRules: rules))
    }

    func context(revision: Int, database: M3SelectedDayResolutionDatabase = .system) throws -> M3SelectedDayResolutionContext {
        try repository.selectedDayResolutionContext(for: day, expectedRevision: revision, timeZone: zone, database: database)
    }

    func installLegacy(_ plan: SelectedDayPlan, occurrenceZone: TimeZone? = nil) throws {
        let anchor = occurrenceZone ?? zone
        let rows = try plan.blocks.map { block in
            M3PlannedOccurrence(occurrenceID: block.id, dateKey: day.storageKey, planRevision: plan.revision,
                                kind: block.kind == .focus ? .focus : .rest,
                                startsAt: try SelectedDayPlanTime.instant(on: day, minute: block.startMinute, in: anchor),
                                endsAt: try SelectedDayPlanTime.instant(on: day, minute: block.endMinute, in: anchor),
                                anchorTimeZoneIdentifier: anchor.identifier)
        }
        try repository.install(copySnapshot(repository.loadSnapshot(), documents: [document(plan)], occurrences: rows))
    }

    func installCompanions(for plan: SelectedDayPlan) throws {
        let start = try SelectedDayPlanTime.instant(on: day, minute: 575, in: zone)
        let actual = M3ActualInterval(executionID: UUID(), kind: .focus, startedAt: start,
                                     endedAt: start.addingTimeInterval(60), plannedOccurrenceID: plan.blocks[0].id,
                                     reasonCode: "b01.retained.execution")
        let reminder = SelectedDayPlanReminderOccurrence(date: day, planRevision: plan.revision,
            sourceBlockID: plan.blocks[0].id, nextBlockID: plan.blocks[1].id, currentBlockID: plan.blocks[0].id,
            phase: .headsUpDelivered, transitionStatus: .headsUpDelivered, latestMinute: 597, reminderGraceMinutes: 5)
        let snapshot = try repository.loadSnapshot()
        try repository.install(copySnapshot(snapshot, actuals: [actual], reminders: [
            .init(dateKey: day.storageKey, payload: try JSONEncoder().encode([reminder]))
        ]))
    }

    func overwriteDetachedPlanPayload(_ payload: Data) throws {
        try M3AuthorityLock.withLock(at: root) {
            var database: OpaquePointer?
            let opened = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil)
            defer { if let database { sqlite3_close(database) } }
            try #require(opened == SQLITE_OK)
            var statement: OpaquePointer?
            try #require(sqlite3_prepare_v2(database, "UPDATE ZM3PLANDOCUMENT SET ZPAYLOAD = ? WHERE ZDATEKEY = ?", -1, &statement, nil) == SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            let bound = payload.withUnsafeBytes { sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32($0.count), transient) }
            try #require(bound == SQLITE_OK)
            try #require(sqlite3_bind_text(statement, 2, day.storageKey, -1, transient) == SQLITE_OK)
            try #require(sqlite3_step(statement) == SQLITE_DONE)
            try #require(sqlite3_changes(database) == 1)
        }
    }

    func sourceFiles() throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: nil).map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }

    func remove() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
}

private final class ResolutionVersionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let values: [String?]
    private var count = 0
    init(_ values: [String?]) { self.values = values }
    var readCount: Int { lock.withLock { count } }
    func read() -> String? {
        lock.withLock {
            let value = values[min(count, values.count - 1)]
            count += 1
            return value
        }
    }
}

private func nextPlan(_ current: SelectedDayPlan, blocks: [SelectedDayPlanBlock]) -> SelectedDayPlan {
    .init(date: current.date, revision: current.revision + 1, blocks: blocks,
          tombstonedBlockIDs: current.tombstonedBlockIDs, immutableBlockIDs: current.immutableBlockIDs,
          resolutionEvidence: current.resolutionEvidence)
}

private func changingNote(_ blocks: [SelectedDayPlanBlock], at index: Int) -> [SelectedDayPlanBlock] {
    blocks.enumerated().map { offset, block in
        guard offset == index else { return block }
        return .init(id: block.id, kind: block.kind, startMinute: block.startMinute, endMinute: block.endMinute,
                     note: block.note + " edited", startPolicyOverride: block.startPolicyOverride,
                     askFirstGraceOverride: block.askFirstGraceOverride)
    }
}

private func document(_ plan: SelectedDayPlan) throws -> M3PlanDocument {
    .init(dateKey: plan.date.storageKey, payload: try JSONEncoder().encode(plan))
}

private func copySnapshot(_ snapshot: M3DataSnapshot, documents: [M3PlanDocument]? = nil,
                          occurrences: [M3PlannedOccurrence]? = nil, actuals: [M3ActualInterval]? = nil,
                          reminders: [M3ReminderDocument]? = nil) -> M3DataSnapshot {
    .init(plannedOccurrences: occurrences ?? snapshot.plannedOccurrences,
          actualIntervals: actuals ?? snapshot.actualIntervals, runtime: snapshot.runtime,
          quarantine: snapshot.quarantine, planDocuments: documents ?? snapshot.planDocuments,
          reminderDocuments: reminders ?? snapshot.reminderDocuments, actionReceipts: snapshot.actionReceipts,
          lifecycleIntervals: snapshot.lifecycleIntervals, actionEvents: snapshot.actionEvents,
          deviceIdentities: snapshot.deviceIdentities, retentionState: snapshot.retentionState,
          planProposals: snapshot.planProposals)
}
#endif
