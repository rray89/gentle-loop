import Foundation
import Testing

@testable import GentleLoopCore

@Suite("Selected-day local plans")
struct SelectedDayPlanTests {
    private let workday = SelectedDayPlanWorkday(
        isEnabled: true,
        startMinute: 9 * 60,
        endMinute: 20 * 60
    )

    @Test("Selected days persist independently across a fresh service")
    func selectedDaysPersistIndependentlyAcrossRestart() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let dayA = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let dayB = SelectedDayPlanDate(year: 2026, month: 8, day: 11)
        let firstService = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            )
        )

        let savedA = try firstService.save(
            blocks: [block(1, .focus, 9 * 60, 10 * 60, "Plan")],
            for: dayA,
            expectedRevision: 0,
            within: workday
        )
        let savedB = try firstService.save(
            blocks: [SelectedDayPlanBlock(
                id: UUID(
                    uuidString: "00000000-0000-0000-0000-000000000002"
                )!,
                kind: .rest,
                startMinute: 12 * 60,
                endMinute: 12 * 60 + 30,
                note: "Lunch",
                startPolicyOverride: .askFirst,
                askFirstGraceOverride: 5 * 60
            )],
            for: dayB,
            expectedRevision: 0,
            within: workday
        )
        let relaunchedService = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            )
        )

        #expect(try relaunchedService.load(for: dayA) == savedA)
        #expect(try relaunchedService.load(for: dayB) == savedB)
        #expect(savedA.blocks != savedB.blocks)
        #expect(savedA.revision == 1)
        #expect(savedB.revision == 1)
        #expect(savedB.blocks.first?.startPolicyOverride == .askFirst)
        #expect(
            savedB.blocks.first?.askFirstGraceOverride
                == TimeInterval(5 * 60)
        )
    }

    @Test("A failed Save leaves the current selected-day plan unchanged")
    func failedSaveIsAtomic() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            )
        )
        let saved = try service.save(
            blocks: [block(1, .focus, 9 * 60, 10 * 60, "Plan")],
            for: day,
            expectedRevision: 0,
            within: workday
        )

        #expect(throws: PlanCommandServiceError.self) {
            try service.save(
                blocks: [
                    block(1, .focus, 9 * 60, 10 * 60, "Plan"),
                    block(2, .rest, 9 * 60 + 30, 10 * 60 + 30, "Overlap"),
                ],
                for: day,
                expectedRevision: saved.revision,
                within: workday
            )
        }

        #expect(try service.load(for: day) == saved)
    }

    @Test("A block cannot cross the local 23:59 day boundary")
    func crossDayBlockIsRejectedWithoutWriting() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let fullDay = SelectedDayPlanWorkday(
            isEnabled: true, startMinute: 0, endMinute: 24 * 60
        )
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(workday: fullDay)
        )
        let crossing = block(9, .focus, 23 * 60 + 58, 24 * 60 + 1, "Crosses midnight")

        #expect(throws: PlanCommandServiceError.invalidPlan(
            .invalidRange(crossing.id)
        )) {
            try service.save(
                blocks: [crossing], for: day, expectedRevision: 0,
                within: fullDay
            )
        }
        #expect(try service.load(for: day) == .empty(for: day))
    }

    @Test("The edit-policy current day rolls at the local midnight boundary")
    func currentLocalDateRollsAtMidnight() throws {
        let clock = MutablePlanTestClock(
            Date(timeIntervalSince1970: 1_786_949_940) // 23:59 PDT
        )
        let policy = SelectedDayPlanEditPolicy(
            now: { clock.now },
            timeZone: try #require(TimeZone(identifier: "America/Vancouver"))
        )

        #expect(policy.currentLocalDate() == SelectedDayPlanDate(
            year: 2026, month: 8, day: 16
        ))
        clock.now = Date(timeIntervalSince1970: 1_786_950_000) // 00:00 PDT
        #expect(policy.currentLocalDate() == SelectedDayPlanDate(
            year: 2026, month: 8, day: 17
        ))
    }

    @Test("Past-day and elapsed-time plan mutations are rejected without writes")
    func pastTimeMutationsAreRejectedWithoutWrites() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let today = SelectedDayPlanDate(year: 2026, month: 8, day: 12)
        let yesterday = SelectedDayPlanDate(year: 2026, month: 8, day: 11)
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            ),
            editPolicy: SelectedDayPlanEditPolicy(
                now: { Date(timeIntervalSince1970: 1_786_554_000) },
                timeZone: try! #require(TimeZone(identifier: "America/Vancouver"))
            )
        )
        let completed = block(1, .focus, 9 * 60, 10 * 60, "Completed")
        let future = block(2, .rest, 11 * 60, 11 * 60 + 15, "Future")

        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try service.save(
                blocks: [completed], for: today, expectedRevision: 0,
                within: workday
            )
        }
        #expect(try service.load(for: today) == .empty(for: today))

        let savedFuture = try service.save(
            blocks: [future], for: today, expectedRevision: 0,
            within: workday
        )
        #expect(
            try service.save(
                blocks: [future], for: today,
                expectedRevision: savedFuture.revision, within: workday
            ) == savedFuture
        )
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try service.save(
                blocks: [completed, future], for: today,
                expectedRevision: savedFuture.revision, within: workday
            )
        }
        #expect(try service.load(for: today) == savedFuture)

        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try service.save(
                blocks: [future], for: yesterday, expectedRevision: 0,
                within: workday
            )
        }
        #expect(try service.load(for: yesterday) == .empty(for: yesterday))
    }

    @Test("Past persisted blocks cannot be edited, deleted, or restored")
    func pastPersistedBlocksRejectEveryMutation() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 11)
        let store = FileSelectedDayPlanStore(rootURL: root)
        let provider = TestSelectedDayPlanWorkdayProvider(workday: workday)
        let setup = PlanCommandService(
            store: store, workdayProvider: provider
        )
        let original = block(1, .focus, 9 * 60, 10 * 60, "History")
        let saved = try setup.save(
            blocks: [original], for: day, expectedRevision: 0,
            within: workday
        )
        let guarded = PlanCommandService(
            store: store,
            workdayProvider: provider,
            editPolicy: SelectedDayPlanEditPolicy(
                now: { Date(timeIntervalSince1970: 1_786_554_000) },
                timeZone: try! #require(
                    TimeZone(identifier: "America/Vancouver")
                )
            )
        )
        let edited = SelectedDayPlanBlock(
            id: original.id, kind: original.kind,
            startMinute: original.startMinute, endMinute: original.endMinute,
            note: "Attempted edit"
        )

        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try guarded.save(
                blocks: [edited], for: day, expectedRevision: saved.revision,
                within: workday
            )
        }
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try guarded.save(
                blocks: [], for: day, expectedRevision: saved.revision,
                within: workday
            )
        }
        #expect(try guarded.load(for: day) == saved)

        let deleted = try setup.delete(
            original, for: day, expectedRevision: saved.revision,
            within: workday
        )
        let movedResurrection = SelectedDayPlanBlock(
            id: original.id, kind: original.kind,
            startMinute: 11 * 60, endMinute: 12 * 60, note: "Generic resurrection"
        )
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try guarded.save(
                blocks: [movedResurrection], for: day,
                expectedRevision: deleted.plan.revision, within: workday
            )
        }
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try guarded.save(
                blocks: [original], for: day,
                expectedRevision: deleted.plan.revision, within: workday
            )
        }
        #expect(try guarded.load(for: day) == deleted.plan)
    }

    @Test("An elapsed saved block cannot be moved into future time")
    func elapsedSavedBlockCannotBeMovedFuture() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 12)
        let store = FileSelectedDayPlanStore(rootURL: root)
        let provider = TestSelectedDayPlanWorkdayProvider(workday: workday)
        let setup = PlanCommandService(store: store, workdayProvider: provider)
        let original = block(7, .focus, 9 * 60, 10 * 60, "Original")
        let saved = try setup.save(
            blocks: [original], for: day, expectedRevision: 0, within: workday
        )
        let guarded = PlanCommandService(
            store: store,
            workdayProvider: provider,
            editPolicy: SelectedDayPlanEditPolicy(
                now: { Date(timeIntervalSince1970: 1_786_554_000) },
                timeZone: try! #require(
                    TimeZone(identifier: "America/Vancouver")
                )
            )
        )
        let moved = SelectedDayPlanBlock(
            id: original.id, kind: original.kind,
            startMinute: 11 * 60, endMinute: 12 * 60, note: "Attempted move"
        )

        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try guarded.save(
                blocks: [moved], for: day,
                expectedRevision: saved.revision, within: workday
            )
        }
        #expect(try guarded.load(for: day) == saved)
    }

    @Test("An elapsed manual Undo cannot restore a deleted block into future time")
    func elapsedManualUndoCannotBecomeFutureBlock() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 12)
        let store = FileSelectedDayPlanStore(rootURL: root)
        let provider = TestSelectedDayPlanWorkdayProvider(workday: workday)
        let setup = PlanCommandService(store: store, workdayProvider: provider)
        let original = block(8, .focus, 9 * 60, 10 * 60, "Deleted original")
        let saved = try setup.save(
            blocks: [original], for: day, expectedRevision: 0, within: workday
        )
        let deleted = try setup.delete(
            original, for: day, expectedRevision: saved.revision, within: workday
        )
        let guarded = PlanCommandService(
            store: store,
            workdayProvider: provider,
            editPolicy: SelectedDayPlanEditPolicy(
                now: { Date(timeIntervalSince1970: 1_786_554_000) },
                timeZone: try! #require(
                    TimeZone(identifier: "America/Vancouver")
                )
            )
        )
        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
            try guarded.restore(
                deleted.receipt, expectedRevision: deleted.plan.revision,
                within: workday
            )
        }
        #expect(try guarded.load(for: day) == deleted.plan)
    }

    @Test("A saved manual deletion can be restored only by a later explicit Save")
    func savedDeletionThenUndoRestorationUsesSeparateWrites() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let originalBlock = block(1, .focus, 9 * 60, 10 * 60, "Plan")
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            )
        )
        let original = try service.save(
            blocks: [originalBlock],
            for: day,
            expectedRevision: 0,
            within: workday
        )

        // Staging in the editor is UI-only; no store write occurs until this
        // explicit deletion Save.
        #expect(try service.load(for: day) == original)
        let deleted = try service.save(
            blocks: [],
            for: day,
            expectedRevision: original.revision,
            within: workday
        )
        #expect(deleted.blocks.isEmpty)
        #expect(deleted.revision == original.revision + 1)

        let restored = try service.save(
            blocks: [originalBlock],
            for: day,
            expectedRevision: deleted.revision,
            within: workday
        )
        let relaunched = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            )
        )

        #expect(restored.revision == deleted.revision + 1)
        #expect(try relaunched.load(for: day) == restored)
    }

    @Test("Revision mismatch cannot overwrite a saved plan")
    func staleSaveDoesNotWrite() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            )
        )
        let saved = try service.save(
            blocks: [block(1, .focus, 9 * 60, 10 * 60, "Plan")],
            for: day,
            expectedRevision: 0,
            within: workday
        )

        #expect(throws: PlanCommandServiceError.self) {
            try service.save(
                blocks: [block(2, .rest, 10 * 60, 10 * 60 + 30, "Break")],
                for: day,
                expectedRevision: 0,
                within: workday
            )
        }

        #expect(try service.load(for: day) == saved)
    }

    @Test("Save rejects a caller workday that differs from its authority")
    func saveRejectsNonCanonicalWorkday() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            )
        )

        #expect(throws: PlanCommandServiceError.self) {
            try service.save(
                blocks: [block(1, .focus, 8 * 60, 9 * 60, "Invalid")],
                for: day,
                expectedRevision: 0,
                within: SelectedDayPlanWorkday(
                    isEnabled: true,
                    startMinute: 8 * 60,
                    endMinute: 20 * 60
                )
            )
        }
        #expect(try service.load(for: day) == .empty(for: day))
    }

    @Test("Separate services serialize same-revision saves")
    func concurrentSameRevisionSavesHaveOneWinner() async throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let first = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            )
        )
        let second = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            )
        )

        async let firstResult: Result<SelectedDayPlan, Error> = Result {
            try first.save(
                blocks: [block(1, .focus, 9 * 60, 10 * 60, "First")],
                for: day,
                expectedRevision: 0,
                within: workday
            )
        }
        async let secondResult: Result<SelectedDayPlan, Error> = Result {
            try second.save(
                blocks: [block(2, .rest, 10 * 60, 10 * 60 + 30, "Second")],
                for: day,
                expectedRevision: 0,
                within: workday
            )
        }
        let results = await [firstResult, secondResult]
        let successes = results.compactMap { try? $0.get() }
        let failures = results.compactMap { result -> PlanCommandServiceError? in
            guard case let .failure(error) = result else { return nil }
            return error as? PlanCommandServiceError
        }

        #expect(successes.count == 1)
        #expect(failures == [.staleRevision(expected: 0, actual: 1)])
        #expect(try first.load(for: day) == successes[0])
    }

    @Test("Reset staging is reversible until the reset commits")
    func resetStagingRestoresOrDiscardsTheWholePlanStore() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            )
        )
        let saved = try service.save(
            blocks: [block(1, .focus, 9 * 60, 10 * 60, "Plan")],
            for: day,
            expectedRevision: 0,
            within: workday
        )

        #expect(try FileSelectedDayPlanStore.stageForReset(at: root))
        #expect(try service.load(for: day) == .empty(for: day))
        try FileSelectedDayPlanStore.restoreAfterFailedReset(at: root)
        #expect(try service.load(for: day) == saved)
        #expect(try FileSelectedDayPlanStore.stageForReset(at: root))
        try FileSelectedDayPlanStore.discardResetStage(at: root)
        #expect(try service.load(for: day) == .empty(for: day))
    }

    @Test("A staged reset rejects concurrent plan writes")
    func stagedResetRejectsNewPlanWrites() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            )
        )
        let saved = try service.save(
            blocks: [block(1, .focus, 9 * 60, 10 * 60, "Plan")],
            for: day,
            expectedRevision: 0,
            within: workday
        )

        #expect(try FileSelectedDayPlanStore.stageForReset(at: root))
        #expect(throws: SelectedDayPlanStoreError.self) {
            try service.save(
                blocks: saved.blocks,
                for: day,
                expectedRevision: saved.revision,
                within: workday
            )
        }
        #expect(throws: SelectedDayPlanStoreError.self) {
            try service.save(
                blocks: [block(2, .rest, 10 * 60, 10 * 60 + 30, "New")],
                for: day,
                expectedRevision: saved.revision,
                within: workday
            )
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
        try FileSelectedDayPlanStore.restoreAfterFailedReset(at: root)
        #expect(try service.load(for: day) == saved)
    }

    @Test("An empty reset sentinel blocks writes through marker commit")
    func emptyResetSentinelBlocksWritesThroughCommit() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            )
        )

        #expect(try FileSelectedDayPlanStore.stageForReset(at: root) == false)
        #expect(throws: SelectedDayPlanStoreError.self) {
            try service.save(
                blocks: [block(1, .focus, 9 * 60, 10 * 60, "Blocked")],
                for: day,
                expectedRevision: 0,
                within: workday
            )
        }
        var markerCompleted = false
        try FileSelectedDayPlanStore.commitResetStage(at: root) {
            markerCompleted = true
            #expect(FileManager.default.fileExists(
                atPath: root.deletingLastPathComponent().appending(
                    path: ".\(root.lastPathComponent).reset-stage",
                    directoryHint: .isDirectory
                ).path
            ))
        }

        #expect(markerCompleted)
        let saved = try service.save(
            blocks: [block(1, .focus, 9 * 60, 10 * 60, "After reset")],
            for: day,
            expectedRevision: 0,
            within: workday
        )
        #expect(try service.load(for: day) == saved)
    }

    @Test("An interrupted empty sentinel resumes staging the live plan root")
    func emptySentinelWithLiveRootResumesStaging() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            )
        )
        let saved = try service.save(
            blocks: [block(1, .focus, 9 * 60, 10 * 60, "Plan")],
            for: day,
            expectedRevision: 0,
            within: workday
        )
        let stage = root.deletingLastPathComponent().appending(
            path: ".\(root.lastPathComponent).reset-stage",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(
            at: stage,
            withIntermediateDirectories: false
        )

        #expect(try FileSelectedDayPlanStore.stageForReset(at: root))
        #expect(!FileManager.default.fileExists(atPath: root.path))
        try FileSelectedDayPlanStore.restoreAfterFailedReset(at: root)

        #expect(try service.load(for: day) == saved)
    }

    @Test("Selected-day validation rejects short, outside-workday, and disabled plans")
    func validationRejectsInvalidCompletePlan() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let service = PlanCommandService(
            store: FileSelectedDayPlanStore(rootURL: root),
            workdayProvider: TestSelectedDayPlanWorkdayProvider(
                workday: workday
            )
        )

        #expect(throws: PlanCommandServiceError.self) {
            try service.save(
                blocks: [block(1, .focus, 9 * 60, 9 * 60 + 2, "Too short")],
                for: day,
                expectedRevision: 0,
                within: workday
            )
        }
        #expect(throws: PlanCommandServiceError.self) {
            try service.save(
                blocks: [block(2, .rest, 8 * 60 + 59, 9 * 60 + 5, "Early")],
                for: day,
                expectedRevision: 0,
                within: workday
            )
        }
        #expect(throws: PlanCommandServiceError.self) {
            try service.save(
                blocks: [block(3, .focus, 9 * 60, 10 * 60, "Disabled")],
                for: day,
                expectedRevision: 0,
                within: SelectedDayPlanWorkday(
                    isEnabled: false,
                    startMinute: 9 * 60,
                    endMinute: 20 * 60
                )
            )
        }
        #expect(try service.load(for: day) == .empty(for: day))
        #expect(throws: PlanCommandServiceError.self) {
            try service.load(
                for: SelectedDayPlanDate(year: 2026, month: 2, day: 30)
            )
        }
    }

    @Test("A newer incompatible schema cannot fall back to an old backup")
    func unsupportedSchemaIsRejected() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let file = root.appending(
            path: "selected-day-\(day.storageKey).json",
            directoryHint: .notDirectory
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        let backup = file.deletingPathExtension().appendingPathExtension(
            "backup.json"
        )
        try Data("""
        {"schemaVersion":1,"plan":{"date":{"year":2026,"month":8,"day":10},"revision":1,"blocks":[]}}
        """.utf8).write(to: backup, options: .atomic)
        try Data("""
        {"schemaVersion":3,"futurePlan":{"opaque":true}}
        """.utf8).write(to: file, options: .atomic)

        #expect(throws: SelectedDayPlanStoreError.self) {
            try FileSelectedDayPlanStore(rootURL: root).load(for: day)
        }
    }

    @Test("Schema-one blocks migrate missing overrides to nil")
    func schemaOneBlockMigratesMissingOverrides() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let day = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let file = root.appending(
            path: "selected-day-\(day.storageKey).json",
            directoryHint: .notDirectory
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        try Data("""
        {"schemaVersion":1,"plan":{"date":{"year":2026,"month":8,"day":10},"revision":1,"blocks":[{"id":"00000000-0000-0000-0000-000000000001","kind":"focus","startMinute":540,"endMinute":600,"note":"Plan"}]}}
        """.utf8).write(to: file, options: .atomic)

        let loaded = try FileSelectedDayPlanStore(rootURL: root).load(for: day)

        #expect(loaded?.blocks.first?.startPolicyOverride == nil)
        #expect(loaded?.blocks.first?.askFirstGraceOverride == nil)
    }

    private func block(
        _ suffix: Int,
        _ kind: SelectedDayPlanBlockKind,
        _ startMinute: Int,
        _ endMinute: Int,
        _ note: String
    ) -> SelectedDayPlanBlock {
        SelectedDayPlanBlock(
            id: UUID(
                uuidString: String(
                    format: "00000000-0000-0000-0000-%012d",
                    suffix
                )
            )!,
            kind: kind,
            startMinute: startMinute,
            endMinute: endMinute,
            note: note
        )
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-selected-day-plan-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
    }

    private func removeTemporaryRoot(_ root: URL) {
        try? FileManager.default.removeItem(at: root)
    }
}

private final class MutablePlanTestClock: @unchecked Sendable {
    var now: Date

    init(_ now: Date) {
        self.now = now
    }
}

private struct TestSelectedDayPlanWorkdayProvider:
    SelectedDayPlanWorkdayProviding
{
    let workday: SelectedDayPlanWorkday

    func workday(for date: SelectedDayPlanDate) throws
        -> SelectedDayPlanWorkday
    {
        workday
    }
}
