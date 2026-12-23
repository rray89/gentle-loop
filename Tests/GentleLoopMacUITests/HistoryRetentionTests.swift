import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M3 History retention", .serialized)
struct HistoryRetentionTests {
    @Test("Retention keeps ordinary transition receipts when their Actual rows are removed")
    func prunedActualKeepsItsOrdinaryReceipt() throws {
        let executionID = UUID()
        let operationID = UUID()
        let endedAt = Date(timeIntervalSince1970: 2_000)
        let actual = M3ActualInterval(
            executionID: executionID,
            kind: .focus,
            startedAt: Date(timeIntervalSince1970: 1_000),
            endedAt: endedAt,
            plannedOccurrenceID: nil,
            reasonCode: "nativeTransition"
        )
        let command = M3ActualTransition(
            operationID: operationID,
            at: endedAt,
            start: nil
        )
        let receipt = M3ActionReceipt(
            operationID: operationID,
            requestData: try JSONEncoder().encode(command),
            resultData: try JSONEncoder().encode(M3ActualTransitionResult(
                endedExecutionID: executionID,
                activeExecutionID: nil
            ))
        )
        let beforeRetention = M3DataSnapshot(
            plannedOccurrences: [], actualIntervals: [actual], runtime: nil,
            quarantine: [], actionReceipts: [receipt]
        )
        try CoreDataM3DataRepository.validateHistorySnapshot(beforeRetention)

        let afterRetention = M3DataSnapshot(
            plannedOccurrences: [], actualIntervals: [], runtime: nil,
            quarantine: [], actionReceipts: [receipt],
            retentionState: M3RetentionState(
                historyClearedBefore: endedAt,
                sampledTimeZoneIdentifier: "America/Vancouver",
                configurationRevision: 1,
                resolutionCode: "iso-monday-first"
            )
        )
        try CoreDataM3DataRepository.validateHistorySnapshot(afterRetention)
    }

    #if DEBUG
    @Test("Preview samples persisted named zone, saved revision and exact Monday without writing")
    func previewAndCancel() throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        let before = try example.repository.loadSnapshot()
        let preview = try example.service.preview(at: HistoryRetentionLabScenario.now)
        #expect(preview.context.anchorTimeZoneIdentifier == "America/Vancouver")
        #expect(preview.context.configurationRevision == 0)
        #expect(preview.sampledCutoff == HistoryRetentionLabScenario.cutoff)
        #expect(preview.eligibleCount == 3); #expect(preview.retainedCount == 3)
        #expect(try example.repository.loadSnapshot() == before)
        #expect(try M3HistoryFiles(root: example.ownership.root).manifest() == nil)
        #expect(try example.reopen() == before)
    }

    @Test("Clear retains crossing/current/open and runtime, plans, settings; all copies are sanitized")
    func completeClear() throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        let original = example.original
        let preview = try example.service.preview(at: HistoryRetentionLabScenario.now)
        let result = try example.service.commit(preview)
        #expect(result.removedCount == 3); #expect(result.retainedCount == 3)
        let cleared = try example.repository.loadSnapshot()
        #expect(Set(cleared.actualIntervals.map(\.executionID)) == Set(original.actualIntervals.filter {
            !M3HistoryRetention.eligible($0, cutoff: preview.retention.historyClearedBefore)
        }.map(\.executionID)))
        #expect(cleared.plannedOccurrences == original.plannedOccurrences)
        #expect(cleared.runtime?.configuration == original.runtime?.configuration)
        #expect(cleared.runtime?.activeExecutionID == original.runtime?.activeExecutionID)
        #expect(cleared.runtime?.onboarding == original.runtime?.onboarding)
        #expect(cleared.reminderDocuments == original.reminderDocuments)
        #expect(cleared.actionReceipts == original.actionReceipts)
        #expect(cleared.deviceIdentities == original.deviceIdentities)
        let state = try session(cleared).state
        let initial = try session(original).state
        #expect(state.activeIntent == initial.activeIntent)
        #expect(state.automation == initial.automation)
        #expect(state.commandResultsByID == initial.commandResultsByID)
        #expect(state.protectionSuppression == initial.protectionSuppression)
        #expect(state.pendingScheduleOccurrence == initial.pendingScheduleOccurrence)
        #expect(state.routineCompletedFocusCount == 7)
        #expect(state.completedIntents.count == 1)
        #expect(cleared.quarantine.isEmpty)
        let boundPlan = try #require(cleared.planDocuments.first { $0.dateKey == "2026-09-16" })
        #expect(try JSONDecoder().decode(SelectedDayPlan.self, from: boundPlan.payload)
            .immutableBlockIDs.contains(TemporalLabScheduleInspectorSample.boundID))
        let files = M3HistoryFiles(root: example.ownership.root)
        #expect(try files.manifest()?.completed == true)
        #expect(try files.verifiedBackup() == cleared)
        try files.verifyRetiredCopies(cutoff: preview.retention.historyClearedBefore)
        let sqlite = try Data(contentsOf: example.repository.storeURL)
        #expect(sqlite.range(of: Data(HistoryRetentionLabScenario.deletedMarker.utf8)) == nil)
        #expect(!FileManager.default.fileExists(atPath: example.ownership.root.appending(path: "session-v1.corrupt-example.json").path))
        #expect(try example.reopen() == cleared)
        let repeated = try example.service.commit(preview)
        #expect(repeated.removedCount == 0)
        #expect(try example.repository.loadSnapshot() == cleared)
    }

    @Test("Interrupted clear resumes from manifest before returning the reopened authority",
          arguments: [M3HistoryRetention.Fault.afterManifest, .duringAuthority, .afterAuthority, .beforeBackup, .beforeSanitization])
    func interruptedClear(_ fault: M3HistoryRetention.Fault) throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        let preview = try example.service.preview(at: HistoryRetentionLabScenario.now)
        #expect(throws: M3HistoryRetentionError.interrupted) { try example.service.commit(preview, fault: fault) }
        let files = M3HistoryFiles(root: example.ownership.root)
        #expect(try files.manifest()?.completed == false)
        #expect(try example.repository.loadSnapshot().actualIntervals.count == ([.afterManifest, .duringAuthority].contains(fault) ? 6 : 3))
        let reopened = try example.reopen()
        #expect(reopened.actualIntervals.count == 3)
        #expect(reopened.retentionState == preview.retention)
        #expect(try files.manifest()?.completed == true)
        #expect(try files.verifiedBackup() == reopened)
        try files.verifyRetiredCopies(cutoff: preview.retention.historyClearedBefore)
    }

    @Test("Saved configuration changes invalidate an open preview without writing a manifest")
    func stalePreview() throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        let preview = try example.service.preview(at: HistoryRetentionLabScenario.now)
        let store = M3GentleLoopConfigurationStore(repository: example.repository)
        let old = try #require(try store.load())
        let next = GentleLoopConfiguration(revision: old.revision + 1, workdayRules: old.workdayRules,
            routineCadence: old.routineCadence, scheduleRules: old.scheduleRules,
            interruptionProtection: old.interruptionProtection, breakExperience: old.breakExperience,
            protectedApplications: old.protectedApplications)
        try store.save(next)
        #expect(throws: M3HistoryRetentionError.stalePreview) { try example.service.commit(preview) }
        #expect(try example.repository.loadSnapshot().actualIntervals.count == 6)
        #expect(try M3HistoryFiles(root: example.ownership.root).manifest() == nil)
    }

    @Test("Absent, fixed-offset or damaged tracking context never falls back to the Mac zone")
    func missingContext() throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        let url = example.ownership.root.appending(path: M3HistoryRetention.contextFilename)
        let files = M3HistoryFiles(root: example.ownership.root, ownership: example.ownership)
        let valid = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        #expect(throws: M3HistoryRetentionError.contextUnavailable) { try example.service.preview(at: HistoryRetentionLabScenario.now) }
        try files.durableWrite(Data("broken".utf8), to: url)
        #expect(throws: M3HistoryRetentionError.contextUnavailable) { try example.service.preview(at: HistoryRetentionLabScenario.now) }
        try files.durableWrite(valid, to: url)
        #expect(throws: M3HistoryRetentionError.contextUnavailable) {
            try M3HistoryTrackingContext(configuration: example.original.runtime!.configuration,
                                          anchorTimeZoneIdentifier: "GMT+0800")
        }
    }

    #endif

    @Test("Exact equality is deleted; crossing and open Actual are kept")
    func exactBoundary() {
        let cutoff = RetentionTestData.cutoff
        func interval(_ start: Double, _ end: Double?) -> M3ActualInterval {
            M3ActualInterval(executionID: UUID(), kind: .focus,
                startedAt: cutoff.addingTimeInterval(start), endedAt: end.map { cutoff.addingTimeInterval($0) },
                plannedOccurrenceID: nil)
        }
        #expect(M3HistoryRetention.eligible(interval(-10, 0), cutoff: cutoff))
        #expect(!M3HistoryRetention.eligible(interval(-10, 1), cutoff: cutoff))
        #expect(!M3HistoryRetention.eligible(interval(0, 10), cutoff: cutoff))
        #expect(!M3HistoryRetention.eligible(interval(-10, nil), cutoff: cutoff))
    }

    #if DEBUG
    @Test("The authority transaction deletes exact-cutoff equality and preserves current/open rows")
    func exactBoundaryInStore() throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        let cutoff = HistoryRetentionLabScenario.cutoff
        let equality = M3ActualInterval(executionID: UUID(), kind: .focus,
            startedAt: cutoff.addingTimeInterval(-60), endedAt: cutoff, plannedOccurrenceID: nil)
        let current = M3ActualInterval(executionID: UUID(), kind: .rest,
            startedAt: cutoff, endedAt: cutoff.addingTimeInterval(60), plannedOccurrenceID: nil)
        let open = M3ActualInterval(executionID: UUID(), kind: .focus,
            startedAt: cutoff.addingTimeInterval(120), endedAt: nil, plannedOccurrenceID: nil)
        try example.repository.install(M3DataSnapshot(plannedOccurrences: [], actualIntervals: [equality, current, open],
            runtime: M3RuntimeState(deviceID: example.original.runtime!.deviceID,
                configuration: example.original.runtime!.configuration, session: nil, onboarding: nil,
                activeExecutionID: open.executionID), quarantine: []))
        let result = try example.service.commit(example.service.preview(at: HistoryRetentionLabScenario.now))
        #expect(result.removedCount == 1)
        #expect(try example.repository.loadSnapshot().actualIntervals == [current, open])
    }

    #endif

    @Test("ISO Monday handles travel, DST midnight gap and repeated midnight using first instant")
    func calendarBoundaries() throws {
        let cases: [(String, String, String, String)] = [
            ("America/Vancouver", "2026-09-18T18:00:00Z", "2026-09-14T07:00:00Z", "iso-monday-first"),
            ("Pacific/Kiritimati", "2026-09-14T02:00:00Z", "2026-09-13T10:00:00Z", "iso-monday-first"),
            ("America/Los_Angeles", "2026-03-09T18:00:00Z", "2026-03-09T07:00:00Z", "iso-monday-first"),
            ("Asia/Tehran", "2021-03-22T12:00:00Z", "2021-03-21T20:30:00Z", "iso-monday-gap-first-valid"),
            ("Antarctica/Vostok", "2023-12-18T12:00:00Z", "2023-12-17T17:00:00Z", "iso-monday-first")
        ]
        for (zone, now, expected, code) in cases {
            let result = try M3HistoryRetention.mondayCutoff(at: iso(now), zoneIdentifier: zone)
            #expect(result.cutoff == iso(expected), "\(zone)")
            #expect(result.code == code, "\(zone)")
        }
    }

    #if DEBUG
    @Test("Date-line rebase cannot move the absolute watermark backwards")
    func monotonicWatermark() throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        let preview = try example.service.preview(at: HistoryRetentionLabScenario.now)
        _ = try example.service.commit(preview)
        let files = M3HistoryFiles(root: example.ownership.root, ownership: example.ownership)
        let context = try M3HistoryTrackingContext(configuration: example.original.runtime!.configuration,
                                                 anchorTimeZoneIdentifier: "Pacific/Kiritimati")
        try files.durableWrite(M3HistoryFiles.encode(context), to: example.ownership.root.appending(path: M3HistoryRetention.contextFilename))
        let rebased = try example.service.preview(at: HistoryRetentionLabScenario.now)
        #expect(rebased.sampledCutoff < preview.sampledCutoff)
        #expect(rebased.retention.historyClearedBefore == preview.retention.historyClearedBefore)
        _ = try example.service.commit(rebased)
        #expect(try example.reopen().retentionState?.historyClearedBefore == preview.retention.historyClearedBefore)
    }

    @Test("V2 execution refuses an unrelated authority advance instead of broadening its frozen copy operation")
    func maximumStoreWatermark() throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        let preview = try example.service.preview(at: HistoryRetentionLabScenario.now)
        _ = try example.service.commit(preview)
        let newer = M3RetentionState(historyClearedBefore: preview.sampledCutoff.addingTimeInterval(86_400),
            sampledTimeZoneIdentifier: "America/Vancouver", configurationRevision: 1, resolutionCode: "iso-monday-first")
        // A synthetic interrupted proof generation: authority has advanced while
        // an older independently readable manifest is still present.
        try example.repository.clearHistoryAtomically(ownership: example.ownership,
            prepare: { _ in newer }, complete: { _, _ in () })
        let advanced = try example.repository.loadSnapshot()
        #expect(advanced.retentionState == newer)
        #expect(advanced.actualIntervals.count == 1)
        let before = try treeBytes(example.ownership.root)
        #expect(throws: M3DataBootstrapError.authorityUnavailable) { try example.reopen() }
        #expect(try treeBytes(example.ownership.root) == before)
        #expect(try M3HistoryFiles(root: example.ownership.root).manifest()?.retention == preview.retention)
    }

    @Test("A no-history preview safely confirms and still protects managed copies")
    func emptyPreview() throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        _ = try example.service.commit(example.service.preview(at: HistoryRetentionLabScenario.now))
        let preview = try example.service.preview(at: HistoryRetentionLabScenario.now)
        #expect(preview.eligibleCount == 0)
        let result = try example.service.commit(preview)
        #expect(result.removedCount == 0); #expect(result.retainedCount == 3)
        #expect(try example.reopen().actualIntervals.count == 3)
    }

    @Test("Malformed manifest blocks both ordinary bootstrap and owned replay without empty reset")
    func malformedManifest() throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        let before = try Data(contentsOf: example.repository.storeURL)
        try M3HistoryFiles(root: example.ownership.root, ownership: example.ownership).durableWrite(Data("broken".utf8),
            to: example.ownership.root.appending(path: M3HistoryRetention.manifestFilename))
        #expect(throws: M3DataBootstrapError.authorityUnavailable) {
            try M3DataBootstrap.open(dataRootURL: example.ownership.root, now: HistoryRetentionLabScenario.now,
                fallbackTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: UUID.init)
        }
        #expect(throws: M3DataBootstrapError.authorityUnavailable) { try example.reopen() }
        #expect(try Data(contentsOf: example.repository.storeURL) == before)
    }

    @Test("Unknown newer evidence is preserved and blocks confirmation")
    func unknownEvidence() throws {
        let example = try HistoryRetentionLabScenario()
        let unknown = example.ownership.root.appending(path: "future-checkpoint-v99.json")
        defer { try? FileManager.default.removeItem(at: unknown); try? example.clearOwnedExample() }
        let preview = try example.service.preview(at: HistoryRetentionLabScenario.now)
        try Data("unknown-newer-evidence".utf8).write(to: unknown)
        #expect(throws: M3HistoryRetentionError.unsafeEvidence) { try example.service.commit(preview) }
        #expect(try Data(contentsOf: unknown) == Data("unknown-newer-evidence".utf8))
        #expect(try example.repository.loadSnapshot().actualIntervals.count == 6)
    }

    @Test("A capability cannot clear a different root or follow a symlink")
    func ownershipBoundaries() throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        let other = try HistoryRetentionLabScenario(); defer { try? other.clearOwnedExample() }
        let wrong = M3HistoryRetention(repository: example.repository, ownership: other.ownership)
        #expect(throws: M3HistoryRetentionError.unsafeEvidence) { try wrong.preview(at: HistoryRetentionLabScenario.now) }
        let preview = try example.service.preview(at: HistoryRetentionLabScenario.now)
        #expect(throws: M3HistoryRetentionError.unsafeEvidence) { try wrong.commit(preview) }
        let symlink = example.ownership.root.appending(path: "session-v1.corrupt-link.json")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: other.repository.storeURL)
        #expect(throws: M3HistoryRetentionError.unsafeEvidence) { try example.service.commit(preview) }
        try FileManager.default.removeItem(at: symlink)
        let hardlink = example.ownership.root.appending(path: "session-v1.corrupt-hardlink.json")
        try FileManager.default.linkItem(at: other.ownership.root.appending(path: "session-v1.json"), to: hardlink)
        #expect(throws: M3HistoryRetentionError.unsafeEvidence) { try example.service.commit(preview) }
        try FileManager.default.removeItem(at: hardlink)
        let marker = example.ownership.root.appending(path: ".history-example-owner")
        let originalMarker = try Data(contentsOf: marker)
        try Data("substituted-owner".utf8).write(to: marker, options: .atomic)
        #expect(throws: M3HistoryRetentionError.unsafeEvidence) { try example.service.commit(preview) }
        try originalMarker.write(to: marker, options: .atomic)
        #expect(try example.repository.loadSnapshot().actualIntervals.count == 6)
        #expect(try other.repository.loadSnapshot().actualIntervals.count == 6)
    }

    @Test("A cleared manifest with old legacy source but missing authority blocks migration and empty reset")
    func noLegacyResurrection() throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        _ = try example.service.commit(example.service.preview(at: HistoryRetentionLabScenario.now))
        let candidate = try M3HistoryExampleOwnership.create()
        defer { if (try? candidate.validate()) != nil { try? FileManager.default.removeItem(at: candidate.root) } }
        let files = M3HistoryFiles(root: candidate.root, ownership: candidate)
        try files.writeManifest(#require(try M3HistoryFiles(root: example.ownership.root).manifest()))
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        let legacy = try encoder.encode(session(example.original))
        try files.durableWrite(legacy, to: candidate.root.appending(path: "session-v1.json"))
        try files.durableWrite(example.original.runtime!.configuration, to: candidate.root.appending(path: "configuration-v1.json"))
        #expect(throws: M3DataBootstrapError.authorityUnavailable) {
            try M3DataBootstrap.openHistoryExample(ownership: candidate, now: HistoryRetentionLabScenario.now)
        }
        #expect(!FileManager.default.fileExists(atPath: candidate.root.appending(path: M3DataBootstrap.storeFilename).path))
        #expect(try Data(contentsOf: candidate.root.appending(path: "session-v1.json")) == legacy)
    }

    @Test("Completed backup tampering and dangling manifest links fail closed")
    func alteredRecoveryEvidence() throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        _ = try example.service.commit(example.service.preview(at: HistoryRetentionLabScenario.now))
        let backup = example.ownership.root.appending(path: M3HistoryRetention.backupFilename)
        try M3HistoryFiles(root: example.ownership.root, ownership: example.ownership).durableWrite(Data("newer-unknown".utf8), to: backup)
        #expect(throws: M3DataBootstrapError.authorityUnavailable) { try example.reopen() }
        #expect(try Data(contentsOf: backup) == Data("newer-unknown".utf8))
        let manifest = example.ownership.root.appending(path: M3HistoryRetention.manifestFilename)
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createSymbolicLink(at: manifest, withDestinationURL: example.ownership.root.appending(path: "missing-evidence"))
        #expect(throws: M3DataBootstrapError.authorityUnavailable) {
            try M3DataBootstrap.open(dataRootURL: example.ownership.root, now: HistoryRetentionLabScenario.now,
                fallbackTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: UUID.init)
        }
        try FileManager.default.removeItem(at: manifest)
    }

    @Test("Completed backup damage blocks preview and an already open confirmation without changing evidence",
          arguments: ["tampered", "missing", "unsupported"])
    func completedEvidenceAdmission(_ damage: String) throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        _ = try example.service.commit(example.service.preview(at: HistoryRetentionLabScenario.now))
        let preview = try example.service.preview(at: HistoryRetentionLabScenario.now)
        let files = M3HistoryFiles(root: example.ownership.root, ownership: example.ownership)
        let backup = example.ownership.root.appending(path: M3HistoryRetention.backupFilename)
        if damage == "missing" {
            try FileManager.default.removeItem(at: backup)
        } else if damage == "unsupported" {
            let bytes = try M3HistoryFiles.encode(BackupEnvelope(version: 99, snapshot: example.repository.loadSnapshot()))
            try files.durableWrite(bytes, to: backup)
            let manifest = try #require(try files.manifest())
            var execution = manifest.execution
            execution?.backupResultDigest = M3HistoryFiles.digest(bytes)
            // A matching digest alone does not authorize an unsupported format.
            try files.writeManifest(M3HistoryRecoveryManifest(version: manifest.version,
                operationID: manifest.operationID, retention: manifest.retention,
                completed: true, backupDigest: M3HistoryFiles.digest(bytes), execution: execution))
        } else {
            try files.durableWrite(Data("damaged-completed-proof".utf8), to: backup)
        }
        try assertAdmissionRejected(example, preview: preview)
    }

    @Test("A store watermark without its independent manifest blocks preview and confirmation",
          arguments: [false, true])
    func missingManifestAdmission(_ keepBackup: Bool) throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        _ = try example.service.commit(example.service.preview(at: HistoryRetentionLabScenario.now))
        let preview = try example.service.preview(at: HistoryRetentionLabScenario.now)
        try FileManager.default.removeItem(at: example.ownership.root.appending(path: M3HistoryRetention.manifestFilename))
        if !keepBackup {
            try FileManager.default.removeItem(at: example.ownership.root.appending(path: M3HistoryRetention.backupFilename))
        }
        try assertAdmissionRejected(example, preview: preview)
    }

    @Test("Owned reopen rejects linked authority before bootstrap writes, with and without retention proof",
          arguments: ["symlink", "hardlink"], [false, true])
    func linkedAuthorityPreflight(_ link: String, _ completed: Bool) throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        let target = try HistoryRetentionLabScenario(); defer { try? target.clearOwnedExample() }
        if completed {
            _ = try example.service.commit(example.service.preview(at: HistoryRetentionLabScenario.now))
        }
        try example.close(); try target.close()
        let authority = example.repository.storeURL
        let saved = example.ownership.root.appending(path: "gentle-loop-v1.failed-link-test.sqlite")
        try FileManager.default.moveItem(at: authority, to: saved)
        defer {
            try? FileManager.default.removeItem(at: authority)
            try? FileManager.default.moveItem(at: saved, to: authority)
        }
        if link == "symlink" {
            try FileManager.default.createSymbolicLink(at: authority, withDestinationURL: target.repository.storeURL)
        } else {
            try FileManager.default.linkItem(at: target.repository.storeURL, to: authority)
        }
        let targetBytes = try treeBytes(target.ownership.root)
        let exampleBytes = try treeBytes(example.ownership.root)
        #expect(throws: M3DataBootstrapError.authorityUnavailable) {
            try M3DataBootstrap.openHistoryExample(ownership: example.ownership, now: HistoryRetentionLabScenario.now)
        }
        #expect(try treeBytes(target.ownership.root) == targetBytes)
        #expect(try treeBytes(example.ownership.root) == exampleBytes)
    }

    @Test("Damaged completed backup blocks reopen before migration-artifact cleanup")
    func preflightBeforeArtifactCleanup() throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        _ = try example.service.commit(example.service.preview(at: HistoryRetentionLabScenario.now))
        try example.close()
        let files = M3HistoryFiles(root: example.ownership.root, ownership: example.ownership)
        try files.durableWrite(Data("damaged-backup-before-open".utf8),
            to: example.ownership.root.appending(path: M3HistoryRetention.backupFilename))
        let artifact = example.ownership.root.appending(path: "gentle-loop-v1.sqlite.pre-v2-\(UUID().uuidString).sqlite")
        try files.durableWrite(Data("preserve-migration-artifact".utf8), to: artifact)
        let before = try treeBytes(example.ownership.root)
        #expect(throws: M3DataBootstrapError.authorityUnavailable) {
            try M3DataBootstrap.openHistoryExample(ownership: example.ownership, now: HistoryRetentionLabScenario.now)
        }
        #expect(try treeBytes(example.ownership.root) == before)
    }

    @Test("Pending replay preserves unsupported or malformed backup evidence before writes",
          arguments: [M3HistoryRetention.Fault.afterManifest, .beforeSanitization], ["unsupported", "malformed"])
    func pendingUnknownBackup(_ fault: M3HistoryRetention.Fault, _ damage: String) throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        let preview = try example.service.preview(at: HistoryRetentionLabScenario.now)
        #expect(throws: M3HistoryRetentionError.interrupted) { try example.service.commit(preview, fault: fault) }
        let files = M3HistoryFiles(root: example.ownership.root, ownership: example.ownership)
        // A decodable newer envelope must not be treated as our interrupted
        // write, even when it appears before our first backup write.
        let bytes = damage == "unsupported"
            ? try M3HistoryFiles.encode(BackupEnvelope(version: 99,
                snapshot: example.repository.loadSnapshot()))
            : Data("malformed-pending-proof".utf8)
        try files.durableWrite(bytes, to: example.ownership.root.appending(path: M3HistoryRetention.backupFilename))
        let snapshot = try example.repository.loadSnapshot()
        let before = try treeBytes(example.ownership.root)
        #expect(throws: (any Error).self) {
            try M3HistoryRetention.replayIfNeeded(repository: example.repository, ownership: example.ownership)
        }
        #expect(try example.repository.loadSnapshot() == snapshot)
        #expect(try treeBytes(example.ownership.root) == before)
        try example.close()
        #expect(throws: M3DataBootstrapError.authorityUnavailable) {
            try M3DataBootstrap.openHistoryExample(ownership: example.ownership, now: HistoryRetentionLabScenario.now)
        }
        #expect(try treeBytes(example.ownership.root) == before)
    }

    @Test("Pending repeat-clear replay accepts its supported prior backup")
    func pendingPriorSupportedBackup() throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        _ = try example.service.commit(example.service.preview(at: HistoryRetentionLabScenario.now))
        let originalBackup = try Data(contentsOf: example.ownership.root.appending(path: M3HistoryRetention.backupFilename))
        let nextWeek = HistoryRetentionLabScenario.now.addingTimeInterval(7 * 86_400)
        let preview = try example.service.preview(at: nextWeek)
        #expect(throws: M3HistoryRetentionError.interrupted) { try example.service.commit(preview, fault: .afterManifest) }
        #expect(try Data(contentsOf: example.ownership.root.appending(path: M3HistoryRetention.backupFilename)) == originalBackup)
        let reopened = try example.reopen()
        #expect(reopened.retentionState == preview.retention)
        #expect(reopened.actualIntervals.count == 1)
        #expect(try M3HistoryFiles(root: example.ownership.root).verifiedBackup() == reopened)
    }

    @Test("A stale compatibility writer cannot resurrect cleared Actual")
    func staleWriter() throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        let preview = try example.service.preview(at: HistoryRetentionLabScenario.now)
        _ = try example.service.commit(preview)
        let writer = try M3SessionSnapshotStore(repository: example.repository)
        #expect(throws: M3DataRepositoryError.invalidRetentionState) { try writer.save(session(example.original)) }
        #expect(try example.repository.loadSnapshot().actualIntervals.count == 3)
    }

    @Test("Production cannot activate even a valid owned-example retention manifest")
    func productionBlocked() throws {
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        _ = try example.service.commit(example.service.preview(at: HistoryRetentionLabScenario.now))
        #expect(throws: M3DataBootstrapError.authorityUnavailable) {
            try M3DataBootstrap.open(dataRootURL: example.ownership.root, now: HistoryRetentionLabScenario.now,
                fallbackTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: UUID.init)
        }
        #expect(try example.reopen().actualIntervals.count == 3)
    }

    #endif

    @Test("Unavailable production Settings has no command; cancel leaves the fixture unchanged")
    @MainActor func settingsFlow() async throws {
        let unavailable = HistorySettingsModel()
        #expect(!unavailable.isAvailable)
        await unavailable.openPreview(); #expect(unavailable.preview == nil)
        #if DEBUG
        let example = try HistoryRetentionLabScenario(); defer { try? example.clearOwnedExample() }
        let service = example.service
        let model = HistorySettingsModel(prepare: { try service.preview(at: HistoryRetentionLabScenario.now) },
                                         commit: { try service.commit($0) })
        await model.openPreview(); #expect(model.preview != nil)
        model.cancel(); #expect(model.preview == nil)
        #expect(try example.repository.loadSnapshot().actualIntervals.count == 6)
        await model.openPreview(); await model.confirm()
        #expect(model.result?.contains("3 older records removed") == true)
        #expect(model.error == nil); #expect(model.preview == nil)
        #expect(try example.reopen().actualIntervals.count == 3)
        #endif
    }

    #if DEBUG
    private struct BackupEnvelope: Codable { let version: Int; let snapshot: M3DataSnapshot }

    private func assertAdmissionRejected(_ example: HistoryRetentionLabScenario,
                                         preview: M3HistoryClearPreview) throws {
        let snapshot = try example.repository.loadSnapshot()
        let before = try treeBytes(example.ownership.root)
        #expect(throws: (any Error).self) { try example.service.preview(at: HistoryRetentionLabScenario.now) }
        #expect(try example.repository.loadSnapshot() == snapshot)
        #expect(try treeBytes(example.ownership.root) == before)
        #expect(throws: (any Error).self) { try example.service.commit(preview) }
        #expect(try example.repository.loadSnapshot() == snapshot)
        #expect(try treeBytes(example.ownership.root) == before)
    }

    private func treeBytes(_ root: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path) {
            let child = root.appending(path: name)
            if try child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                for (path, bytes) in try treeBytes(child) { result[name + "/" + path] = bytes }
            } else { result[name] = try Data(contentsOf: child) }
        }
        return result
    }

    #endif

    private func iso(_ string: String) -> Date { ISO8601DateFormatter().date(from: string)! }
    private func session(_ snapshot: M3DataSnapshot) throws -> SessionSnapshot {
        try JSONDecoder().decode(SessionSnapshot.self, from: #require(snapshot.runtime?.session))
    }
}
