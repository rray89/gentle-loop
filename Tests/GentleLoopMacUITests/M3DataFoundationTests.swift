import CoreData
import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("M3 local data foundation")
struct M3DataFoundationTests {
    @Test("schema V2 round-trips planned, actual, and runtime data")
    func schemaV2RoundTrip() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let plan = planned(id: id(1), start: 60, end: 240)
        let runtime = M3RuntimeState(
            deviceID: id(2),
            configuration: try validConfigurationData(),
            session: nil,
            onboarding: nil,
            activeExecutionID: id(3)
        )
        let actual = M3ActualInterval(
            executionID: id(3),
            kind: .focus,
            startedAt: date(110),
            endedAt: nil,
            plannedOccurrenceID: plan.occurrenceID
        )
        let lifecycle = M3LifecycleInterval(
            intervalID: id(4),
            kind: .away,
            startedAt: date(10),
            endedAt: date(20),
            reasonCode: "screenLocked"
        )
        let action = M3ActionEvent(
            eventID: id(5),
            idempotencyKey: id(6),
            occurredAt: date(30),
            kind: "manualStart"
        )
        let identity = M3DeviceIdentity(
            deviceID: id(2),
            createdAt: date(1)
        )
        let retention = M3RetentionState(
            historyClearedBefore: date(1),
            sampledTimeZoneIdentifier: "GMT",
            configurationRevision: 0,
            resolutionCode: "exact"
        )
        let proposal = M3PlanProposalDocument(
            proposalID: id(7),
            payload: Data("proposal".utf8)
        )
        let document = try planDocument(
            id: id(1), startMinute: 1, endMinute: 4
        )

        try repository.install(M3DataSnapshot(
            plannedOccurrences: [plan],
            actualIntervals: [actual],
            runtime: runtime,
            quarantine: [],
            planDocuments: [document],
            lifecycleIntervals: [lifecycle],
            actionEvents: [action],
            deviceIdentities: [identity],
            retentionState: retention,
            planProposals: [proposal]
        ))
        try repository.shutdown()

        let reopened = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let reopenedSnapshot = try reopened.loadSnapshot()
        #expect(reopenedSnapshot.plannedOccurrences == [plan])
        #expect(reopenedSnapshot.actualIntervals == [actual])
        #expect(reopenedSnapshot.runtime == runtime)
        #expect(reopenedSnapshot.quarantine.isEmpty)
        #expect(reopenedSnapshot.planDocuments == [document])
        #expect(reopenedSnapshot.lifecycleIntervals == [lifecycle])
        #expect(reopenedSnapshot.actionEvents == [action])
        #expect(reopenedSnapshot.deviceIdentities == [identity])
        #expect(reopenedSnapshot.retentionState == retention)
        #expect(reopenedSnapshot.planProposals == [proposal])
        #expect(CoreDataM3DataRepository.schemaVersion == 2)
    }

    @Test("Repeated failed-open cleanup releases the store and preserves unrelated evidence")
    func repeatedFailedOpenCleanup() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        try installEmptyAuthority(in: repository, deviceID: id(20))
        let snapshot = try repository.loadSnapshot()
        try repository.shutdown()
        let before = try Data(contentsOf: fixture.storeURL)
        let unknown = fixture.root.appending(path: "unowned-evidence")
        let evidence = Data("synthetic evidence must survive".utf8)
        try evidence.write(to: unknown)
        // Opening has attached/validated before artifact inspection rejects a
        // non-regular candidate. Its catch must close under the caller's lease,
        // without trying to reacquire that lease on Core Data's queue.
        let malformed = fixture.root.appending(path: "gentle-loop-v1.sqlite.pre-v2-\(UUID().uuidString).sqlite")
        try FileManager.default.createDirectory(at: malformed, withIntermediateDirectories: false)
        for _ in 0..<2 {
            #expect(throws: M3DataRepositoryError.storeUnavailable) {
                try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
            }
            #expect(try Data(contentsOf: fixture.storeURL) == before)
            #expect(try Data(contentsOf: unknown) == evidence)
            #expect(FileManager.default.fileExists(atPath: malformed.path))
        }
        try FileManager.default.removeItem(at: malformed)
        let reopened = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        #expect(try reopened.loadSnapshot() == snapshot)
        try reopened.shutdown()
        try reopened.shutdown()
        #expect(try Data(contentsOf: unknown) == evidence)
    }

    #if DEBUG
    // V1 model construction and migration fault injection are Debug-only seams.
    @Test("V1 migrates without losing any snapshot field or legacy migration metadata", arguments: [false, true])
    func v1MigrationPreservesAuthorityAndAllowsReentry(hasProtectedApplications: Bool) throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try CoreDataM3DataRepository.createV1Fixture(storeURL: fixture.storeURL)
        let plan = planned(id: id(1), start: 60, end: 240)
        var settings = validConfiguration()
        settings.interruptionProtection = InterruptionProtectionConfiguration(
            idleThreshold: 7 * 60, excludedBundleIdentifiers: ["test.legacy"]
        )
        if hasProtectedApplications {
            settings.protectedApplications = [ProtectedApplicationSelection(
                bundleIdentifier: "Test.Editor", displayName: "Saved Editor"
            )]
        }
        var configurationJSON = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(settings)
        ) as? [String: Any])
        if !hasProtectedApplications {
            // Real pre-selection V1 databases have no such key; migration must
            // preserve those bytes while the current typed decoder defaults it.
            configurationJSON.removeValue(forKey: "protectedApplications")
        }
        configurationJSON["opaqueFixtureExtension"] = ["value": "retained exactly"]
        let configuration = try JSONSerialization.data(withJSONObject: configurationJSON)
            + Data(" \n".utf8)
        let opaque = Data([0, 255, 42, 0])
        try source.install(M3DataSnapshot(
            plannedOccurrences: [plan],
            actualIntervals: [
                M3ActualInterval(
                    executionID: id(3), kind: .rest,
                    startedAt: date(10), endedAt: date(20),
                    plannedOccurrenceID: nil, reasonCode: "manualRest",
                    evidencePayload: opaque
                ),
                M3ActualInterval(
                    executionID: id(4), kind: .focus,
                    startedAt: date(100), endedAt: nil,
                    plannedOccurrenceID: plan.occurrenceID,
                    reasonCode: "selectedPlan", evidencePayload: opaque,
                    workdaySnapshot: M3WorkdaySnapshot(
                        ruleID: id(5), ruleRevision: 3, localDayKey: "1970-01-01",
                        startsAt: date(0), endsAt: date(86_400), timeZoneIdentifier: "GMT"
                    )
                ),
            ],
            runtime: M3RuntimeState(
                deviceID: id(2), configuration: configuration,
                session: nil, onboarding: nil, activeExecutionID: id(4), sessionRevision: 7
            ),
            quarantine: [M3QuarantineRecord(
                id: id(6), sourceName: "oldHistory", reason: "unreadable", payload: opaque
            )],
            planDocuments: [planDocument(id: id(1), startMinute: 1, endMinute: 4)],
            reminderDocuments: [M3ReminderDocument(
                dateKey: "1970-01-01", payload: Data("[ ]\n".utf8)
            )],
            lifecycleIntervals: [M3LifecycleInterval(
                intervalID: id(7), kind: .away, startedAt: date(30), endedAt: date(40),
                reasonCode: "screenLocked", evidencePayload: opaque
            )],
            actionEvents: [M3ActionEvent(
                eventID: id(8), idempotencyKey: id(9), occurredAt: date(41),
                kind: "manualStart", payload: opaque
            )],
            deviceIdentities: [M3DeviceIdentity(deviceID: id(2), createdAt: date(1))],
            retentionState: M3RetentionState(
                historyClearedBefore: date(1), sampledTimeZoneIdentifier: "GMT",
                configurationRevision: 3, resolutionCode: "exact"
            ),
            planProposals: [M3PlanProposalDocument(proposalID: id(10), payload: opaque)]
        ))
        let rest = M3ActualTransition(
            operationID: id(11), at: date(120),
            start: M3ActualStart(executionID: id(12), kind: .rest, plannedOccurrenceID: nil)
        )
        let restResult = try source.transitionActual(rest)
        try source.recordLegacyMigration(
            completedAt: date(2), backupURL: fixture.root.appending(path: "original-json"),
            sessionID: id(13)
        )
        let original = try source.loadSnapshot()
        let oldMetadata = try source.loadStoreMetadata()
        #expect(oldMetadata.schemaVersion == 1)
        try source.shutdown()
        var oldMetadataOnDisk = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType, at: fixture.storeURL,
            options: [NSReadOnlyPersistentStoreOption: true]
        )
        #expect(oldMetadataOnDisk[NSStoreModelVersionIdentifiersKey] as? [String] == ["M3DataV1"])

        oldMetadataOnDisk["GentleLoopOpaqueFixtureMetadata"] = opaque
        try NSPersistentStoreCoordinator.setMetadata(
            oldMetadataOnDisk, forPersistentStoreOfType: NSSQLiteStoreType,
            at: fixture.storeURL, options: nil
        )
        let migrated = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        #expect(try migrated.loadSnapshot() == original)
        #expect(try migrated.loadSnapshot().runtime?.configuration == configuration)
        #expect(try M3GentleLoopConfigurationStore(repository: migrated).load() == settings)
        #expect(try migrated.loadStoreMetadata() == M3StoreMetadata(
            schemaVersion: 2, legacyMigrationCompletedAt: oldMetadata.legacyMigrationCompletedAt,
            legacyBackupPath: oldMetadata.legacyBackupPath,
            migrationSessionID: oldMetadata.migrationSessionID
        ))
        #expect(try migrated.transitionActual(rest) == restResult)
        #expect(try migrated.loadSnapshot() == original)
        let migratedMetadataOnDisk = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType, at: fixture.storeURL,
            options: [NSReadOnlyPersistentStoreOption: true]
        )
        #expect(migratedMetadataOnDisk["GentleLoopOpaqueFixtureMetadata"] as? Data == opaque)
        #expect(try fixture.migrationFiles().isEmpty)
        let reentry = M3ActualTransition(
            operationID: id(14), at: date(150),
            start: M3ActualStart(executionID: id(15), kind: .focus, plannedOccurrenceID: id(1))
        )
        let reentryResult = try migrated.transitionActual(reentry)
        _ = try migrated.transitionActual(M3ActualTransition(operationID: id(16), at: date(180), start: nil))
        let completed = try migrated.loadSnapshot()
        #expect(completed.actualIntervals.map(\.executionID) == [id(3), id(4), id(12), id(15)])
        #expect(completed.actualIntervals.compactMap(\.plannedOccurrenceID) == [id(1), id(1)])
        #expect(completed.actualIntervals.first == original.actualIntervals.first)
        #expect(completed.plannedOccurrences == original.plannedOccurrences)
        try migrated.shutdown()
        let reopened = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        #expect(try reopened.loadSnapshot() == completed)
        #expect(try reopened.loadSnapshot().runtime?.configuration == configuration)
        #expect(try M3GentleLoopConfigurationStore(repository: reopened).load() == settings)
        #expect(try reopened.transitionActual(reentry) == reentryResult)
        #expect(try reopened.loadSnapshot() == completed)
        #expect(try fixture.migrationFiles().isEmpty)
        try reopened.shutdown()
    }

    @Test("V1 migration failures preserve original bytes and remain retryable", arguments: [
        CoreDataM3DataRepository.MigrationFault.invalidCandidate, .beforePromotion, .afterPromotion,
    ])
    func v1MigrationFailureRollsBack(fault: CoreDataM3DataRepository.MigrationFault) throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try CoreDataM3DataRepository.createV1Fixture(storeURL: fixture.storeURL)
        try installEmptyAuthority(in: source, deviceID: id(20))
        let snapshot = try source.loadSnapshot()
        try source.shutdown()
        let bytes = try Data(contentsOf: fixture.storeURL)
        #expect(throws: M3DataRepositoryError.storeUnavailable) {
            try CoreDataM3DataRepository.open(storeURL: fixture.storeURL, migrationFault: fault)
        }
        #expect(try Data(contentsOf: fixture.storeURL) == bytes)
        #expect(try fixture.migrationFiles().isEmpty)
        let reopened = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        #expect(try reopened.loadSnapshot() == snapshot)
        #expect(try reopened.loadStoreMetadata().schemaVersion == 2)
        try reopened.shutdown()
    }

    @Test("unknown versions and corrupt V1 data block migration without changing source", arguments: [
        "schemaVersion", "runtimeLink", "journal",
    ])
    func v1MigrationRejectsUnsafeSource(corruption: String) throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try CoreDataM3DataRepository.createV1Fixture(storeURL: fixture.storeURL)
        try installEmptyAuthority(in: source, deviceID: id(20))
        try source.shutdown()
        let coordinator = NSPersistentStoreCoordinator(
            managedObjectModel: CoreDataM3DataRepository.modelV1ForTesting()
        )
        let store = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType, configurationName: nil, at: fixture.storeURL,
            options: [NSSQLitePragmasOption: ["journal_mode": "DELETE"]]
        )
        if corruption != "journal" {
            let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
            context.persistentStoreCoordinator = coordinator
            try context.performAndWait {
                let name = corruption == "schemaVersion" ? "M3StoreMetadata" : "M3RuntimeState"
                let object = try #require(context.fetch(NSFetchRequest<NSManagedObject>(entityName: name)).first)
                if corruption == "schemaVersion" {
                    object.setValue(999, forKey: "schemaVersion")
                } else {
                    object.setValue(id(21), forKey: "activeExecutionID")
                }
                try context.save()
                context.reset()
            }
        }
        try coordinator.remove(store)
        if corruption == "journal" {
            try Data("unresolved journal".utf8).write(to: URL(fileURLWithPath: fixture.storeURL.path + "-journal"))
        }
        let bytes = try Data(contentsOf: fixture.storeURL)
        #expect(throws: (any Error).self) {
            try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        }
        #expect(try Data(contentsOf: fixture.storeURL) == bytes)
        #expect(try fixture.migrationFiles().isEmpty)
    }

    @Test("unknown Core Data model identifiers or entity hashes are never migrated", arguments: [false, true])
    func unknownCoreDataModelIsRejected(changedEntity: Bool) throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let model = CoreDataM3DataRepository.modelV1ForTesting()
        if changedEntity {
            let attribute = NSAttributeDescription()
            attribute.name = "futureField"
            attribute.attributeType = .stringAttributeType
            attribute.isOptional = true
            model.entitiesByName["M3ActualInterval"]!.properties.append(attribute)
        } else {
            model.versionIdentifiers = ["M3DataV999"]
        }
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType, configurationName: nil, at: fixture.storeURL,
            options: [NSSQLitePragmasOption: ["journal_mode": "DELETE"]]
        )
        try coordinator.remove(store)
        let bytes = try Data(contentsOf: fixture.storeURL)
        #expect(throws: M3DataRepositoryError.storeUnavailable) {
            try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        }
        #expect(try Data(contentsOf: fixture.storeURL) == bytes)
        #expect(try fixture.migrationFiles().isEmpty)
    }

    @Test("a validated reopen removes interrupted migration copies before exposing history")
    func interruptedMigrationCopiesAreCleaned() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try CoreDataM3DataRepository.createV1Fixture(storeURL: fixture.storeURL)
        try installEmptyAuthority(in: source, deviceID: id(20))
        try source.shutdown()
        let leftover = fixture.root.appending(path: fixture.storeURL.lastPathComponent + ".pre-v2-" + UUID().uuidString + ".sqlite")
        try FileManager.default.copyItem(at: fixture.storeURL, to: leftover)
        let migrated = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        #expect(try fixture.migrationFiles().isEmpty)
        try migrated.shutdown()
        // Include a lone journal from an interrupted rehearsal whose main
        // candidate file was already removed during recovery.
        try Data("old history".utf8).write(to: URL(fileURLWithPath: leftover.path + "-journal"))
        let reopened = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        #expect(try fixture.migrationFiles().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: leftover.path + "-journal"))
        try reopened.shutdown()
    }

    @Test("concurrent V1 opens serialize migration and expose the same V2 authority")
    func concurrentV1OpensSerializeMigration() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try CoreDataM3DataRepository.createV1Fixture(storeURL: fixture.storeURL)
        try installEmptyAuthority(in: source, deviceID: id(20))
        let original = try source.loadSnapshot()
        try source.shutdown()
        let url = fixture.storeURL
        let firstOpen = Task.detached { try CoreDataM3DataRepository.open(storeURL: url) }
        let secondOpen = Task.detached { try CoreDataM3DataRepository.open(storeURL: url) }
        let first = try await firstOpen.value
        let second = try await secondOpen.value
        #expect(try first.loadSnapshot() == original)
        #expect(try second.loadSnapshot() == original)
        #expect(try first.loadStoreMetadata().schemaVersion == 2)
        #expect(try second.loadStoreMetadata().schemaVersion == 2)
        #expect(try fixture.migrationFiles().isEmpty)
        try first.shutdown()
        try second.shutdown()
    }

    #endif

    @Test("same occurrence still cannot have multiple open Actual segments")
    func sameOccurrenceMultipleOpenRejected() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        try installEmptyAuthority(in: repository, deviceID: id(20))
        let original = try repository.loadSnapshot()
        #expect(throws: M3DataRepositoryError.multipleOpenActualIntervals) {
            try repository.install(M3DataSnapshot(
                plannedOccurrences: [],
                actualIntervals: [30, 31].map { suffix in
                    M3ActualInterval(executionID: id(suffix), kind: .focus,
                        startedAt: date(TimeInterval(suffix)), endedAt: nil,
                        plannedOccurrenceID: id(32))
                },
                runtime: original.runtime, quarantine: []
            ))
        }
        #expect(try repository.loadSnapshot() == original)
        try repository.shutdown()
    }

    @Test("full validation rejects opaque compatibility payloads")
    func rejectsOpaqueCompatibilityPayloads() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        #expect(throws: M3DataRepositoryError.invalidTypedPayload) {
            try repository.install(M3DataSnapshot(
                plannedOccurrences: [],
                actualIntervals: [],
                runtime: M3RuntimeState(
                    deviceID: id(8),
                    configuration: Data("settings".utf8),
                    session: Data("runtime".utf8),
                    onboarding: nil,
                    activeExecutionID: nil
                ),
                quarantine: []
            ))
        }
    }

    @Test("one transaction ends the open Actual and starts its replacement")
    func atomicActualTransition() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let first = id(10)
        let second = id(11)
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [],
            actualIntervals: [M3ActualInterval(
                executionID: first,
                kind: .focus,
                startedAt: date(10),
                endedAt: nil,
                plannedOccurrenceID: nil
            )],
            runtime: M3RuntimeState(
                deviceID: id(12),
                configuration: try validConfigurationData(),
                session: nil,
                onboarding: nil,
                activeExecutionID: first
            ),
            quarantine: []
        ))

        let result = try repository.transitionActual(M3ActualTransition(
            operationID: id(13),
            at: date(20),
            start: M3ActualStart(
                executionID: second,
                kind: .rest,
                plannedOccurrenceID: nil
            )
        ))

        #expect(result == M3ActualTransitionResult(
            endedExecutionID: first,
            activeExecutionID: second
        ))
        let snapshot = try repository.loadSnapshot()
        #expect(snapshot.actualIntervals == [
            M3ActualInterval(
                executionID: first,
                kind: .focus,
                startedAt: date(10),
                endedAt: date(20),
                plannedOccurrenceID: nil
            ),
            M3ActualInterval(
                executionID: second,
                kind: .rest,
                startedAt: date(20),
                endedAt: nil,
                plannedOccurrenceID: nil,
                reasonCode: "nativeTransition"
            ),
        ])
        #expect(snapshot.runtime?.activeExecutionID == second)
        #expect(snapshot.runtime?.session == nil)
    }

    @Test("invalid transition rolls back and leaves the open Actual unchanged")
    func invalidTransitionRollsBack() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let first = id(20)
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [],
            actualIntervals: [M3ActualInterval(
                executionID: first,
                kind: .focus,
                startedAt: date(20),
                endedAt: nil,
                plannedOccurrenceID: nil
            )],
            runtime: M3RuntimeState(
                deviceID: id(21),
                configuration: try validConfigurationData(),
                session: nil,
                onboarding: nil,
                activeExecutionID: first
            ),
            quarantine: []
        ))

        #expect(throws: M3DataRepositoryError.invalidActualInterval) {
            try repository.transitionActual(M3ActualTransition(
                operationID: id(22),
                at: date(20),
                start: M3ActualStart(
                    executionID: id(23),
                    kind: .rest,
                    plannedOccurrenceID: nil
                )
            ))
        }
        #expect(try repository.loadSnapshot().actualIntervals == [
            M3ActualInterval(
                executionID: first,
                kind: .focus,
                startedAt: date(20),
                endedAt: nil,
                plannedOccurrenceID: nil
            ),
        ])
    }

    @Test("replaying an operation returns its durable result without duplicates")
    func idempotentTransition() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let operation = M3ActualTransition(
            operationID: id(30),
            at: date(30),
            start: M3ActualStart(
                executionID: id(31),
                kind: .focus,
                plannedOccurrenceID: nil
            )
        )
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [],
            actualIntervals: [],
            runtime: M3RuntimeState(
                deviceID: id(32), configuration: try validConfigurationData(), session: nil,
                onboarding: nil, activeExecutionID: nil
            ),
            quarantine: []
        ))

        let first = try repository.transitionActual(operation)
        let resetRollbackSnapshot = try repository.loadSnapshot()
        try repository.install(resetRollbackSnapshot)
        try repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let replay = try reopened.transitionActual(operation)

        #expect(replay == first)
        #expect(try reopened.loadSnapshot().actualIntervals.count == 1)
        #expect(throws: M3DataRepositoryError.duplicateOperationID) {
            try reopened.transitionActual(M3ActualTransition(
                operationID: operation.operationID,
                at: date(31),
                start: nil
            ))
        }
    }

    @Test("separate authority roots never expose each other's data")
    func storeRootsAreIsolated() throws {
        let firstFixture = try Fixture()
        let secondFixture = try Fixture()
        defer {
            firstFixture.remove()
            secondFixture.remove()
        }
        let first = try CoreDataM3DataRepository.open(
            storeURL: firstFixture.storeURL
        )
        let second = try CoreDataM3DataRepository.open(
            storeURL: secondFixture.storeURL
        )
        try first.install(M3DataSnapshot(
            plannedOccurrences: [], actualIntervals: [],
            runtime: M3RuntimeState(
                deviceID: id(34), configuration: try validConfigurationData(anchor: .gmt),
                session: nil, onboarding: nil, activeExecutionID: nil
            ), quarantine: []
        ))
        try M3SelectedDayPlanStore(
            repository: first,
            timeZone: TimeZone(secondsFromGMT: 0)!
        ).replace(
            selectedPlan(id: id(35), startMinute: 1, endMinute: 4),
            expectedRevision: 0
        )

        #expect(try first.loadSnapshot().plannedOccurrences.count == 1)
        #expect(try second.loadSnapshot().plannedOccurrences.isEmpty)
    }

    @Test("previously bound plans reject deletion and preserve historical Actual")
    func planEditPreservesHistoricalActual() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let plan = planned(id: id(40), start: 60, end: 240)
        let actual = M3ActualInterval(
            executionID: id(41),
            kind: .focus,
            startedAt: date(45),
            endedAt: date(60),
            plannedOccurrenceID: plan.occurrenceID
        )
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [plan],
            actualIntervals: [actual],
            runtime: M3RuntimeState(
                deviceID: id(42), configuration: try validConfigurationData(),
                session: nil, onboarding: nil, activeExecutionID: nil
            ),
            quarantine: [],
            planDocuments: [planDocument(
                id: id(40), startMinute: 1, endMinute: 4
            )]
        ))

        #expect(throws: PlanCommandServiceError.pastTimeReadOnly) {
        try M3SelectedDayPlanStore(
            repository: repository,
            timeZone: TimeZone(secondsFromGMT: 0)!
        ).replace(
            SelectedDayPlan(
                date: SelectedDayPlanDate(year: 1970, month: 1, day: 1),
                revision: 2,
                blocks: [],
                tombstonedBlockIDs: [id(40)]
            ),
            expectedRevision: 1
        )
        }

        let snapshot = try repository.loadSnapshot()
        #expect(snapshot.plannedOccurrences == [plan])
        #expect(snapshot.actualIntervals == [actual])
    }

    @Test("an unchanged plan save preserves durable reminder evidence")
    func unchangedPlanSavePreservesReminderEvidence() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [],
            actualIntervals: [],
            runtime: M3RuntimeState(
                deviceID: id(43),
                configuration: try validConfigurationData(anchor: .gmt),
                session: nil,
                onboarding: nil,
                activeExecutionID: nil
            ),
            quarantine: []
        ))
        let date = SelectedDayPlanDate(year: 1970, month: 1, day: 1)
        let plan = SelectedDayPlan(
            date: date,
            revision: 1,
            blocks: [
                SelectedDayPlanBlock(
                    id: id(44), kind: .focus,
                    startMinute: 1, endMinute: 4, note: "focus"
                ),
                SelectedDayPlanBlock(
                    id: id(45), kind: .rest,
                    startMinute: 4, endMinute: 8, note: "rest"
                ),
            ]
        )
        let planStore = M3SelectedDayPlanStore(
            repository: repository,
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        let committed = try planStore.replace(plan, expectedRevision: 0)
        let reminder = SelectedDayPlanReminderOccurrence(
            date: date,
            planRevision: plan.revision,
            sourceBlockID: id(44),
            nextBlockID: id(45),
            currentBlockID: id(44),
            phase: .pending,
            transitionStatus: .pending,
            latestMinute: 3,
            reminderGraceMinutes: 5
        )
        let reminderStore = M3SelectedDayPlanReminderOccurrenceStore(
            repository: repository
        )
        try reminderStore.save(reminder)

        try planStore.replace(committed, expectedRevision: committed.revision)

        #expect(try reminderStore.load(for: date) == [reminder])
    }

    @Test("overlapping plans and Actual intervals are rejected")
    func rejectsOverlaps() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        #expect(throws: M3DataRepositoryError.plannedOverlap) {
            try repository.install(M3DataSnapshot(
                plannedOccurrences: [planned(id: id(50), start: 60, end: 240),
                                     planned(id: id(51), start: 120, end: 300)],
                actualIntervals: [], runtime: nil, quarantine: []
            ))
        }
        #expect(throws: M3DataRepositoryError.actualOverlap) {
            try repository.install(M3DataSnapshot(
                plannedOccurrences: [],
                actualIntervals: [
                    M3ActualInterval(
                        executionID: id(52), kind: .focus,
                        startedAt: date(0), endedAt: date(20),
                        plannedOccurrenceID: nil
                    ),
                    M3ActualInterval(
                        executionID: id(53), kind: .rest,
                        startedAt: date(10), endedAt: date(30),
                        plannedOccurrenceID: nil
                    ),
                ],
                runtime: nil,
                quarantine: []
            ))
        }
    }

    @Test("full validation rejects a plan document projection mismatch")
    func rejectsPlanProjectionMismatch() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        #expect(throws: M3DataRepositoryError.inconsistentPlanProjection) {
            try repository.install(M3DataSnapshot(
                plannedOccurrences: [planned(
                    id: id(50), start: 60, end: 300
                )],
                actualIntervals: [],
                runtime: M3RuntimeState(
                    deviceID: id(51),
                    configuration: try validConfigurationData(),
                    session: nil,
                    onboarding: nil,
                    activeExecutionID: nil
                ),
                quarantine: [],
                planDocuments: [planDocument(
                    id: id(50), startMinute: 1, endMinute: 4
                )]
            ))
        }
    }

    @Test("returning to a planned Focus preserves separate durable executions")
    func plannedOccurrenceReentryRoundTrips() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let plan = planned(id: id(54), start: 60, end: 240)
        let runtime = M3RuntimeState(
            deviceID: id(55),
            configuration: try validConfigurationData(),
            session: nil,
            onboarding: nil,
            activeExecutionID: id(56)
        )
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [plan],
            actualIntervals: [M3ActualInterval(
                executionID: id(56), kind: .focus,
                startedAt: date(100), endedAt: nil,
                plannedOccurrenceID: plan.occurrenceID
            )],
            runtime: runtime,
            quarantine: [],
            planDocuments: [planDocument(
                id: plan.occurrenceID,
                startMinute: 1,
                endMinute: 4
            )]
        ))
        let rest = M3ActualTransition(
            operationID: id(58), at: date(120),
            start: M3ActualStart(
                executionID: id(57), kind: .rest,
                plannedOccurrenceID: nil
            )
        )
        let restResult = try repository.transitionActual(rest)
        let closedFocus = try #require(
            repository.loadSnapshot().actualIntervals.first
        )
        let reentry = M3ActualTransition(
            operationID: id(60), at: date(150),
            start: M3ActualStart(
                executionID: id(59), kind: .focus,
                plannedOccurrenceID: plan.occurrenceID
            )
        )
        let result = try repository.transitionActual(reentry)
        #expect(result == M3ActualTransitionResult(
            endedExecutionID: id(57), activeExecutionID: id(59)
        ))
        let activeSnapshot = try repository.loadSnapshot()
        #expect(activeSnapshot.actualIntervals.first == closedFocus)
        #expect(activeSnapshot.actualIntervals.filter { $0.endedAt == nil }
            .map(\.executionID) == [id(59)])
        #expect(activeSnapshot.plannedOccurrences == [plan])

        // Reusing an execution identity is still invalid, and a rejected
        // transition must not close or rewrite the current segment.
        #expect(throws: M3DataRepositoryError.duplicateExecutionID) {
            try repository.transitionActual(M3ActualTransition(
                operationID: id(61), at: date(170),
                start: M3ActualStart(
                    executionID: id(56), kind: .focus,
                    plannedOccurrenceID: plan.occurrenceID
                )
            ))
        }
        #expect(try repository.loadSnapshot() == activeSnapshot)
        _ = try repository.transitionActual(M3ActualTransition(
            operationID: id(62), at: date(180), start: nil
        ))
        try repository.shutdown()

        let reopened = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let beforeReplay = try reopened.loadSnapshot()
        #expect(beforeReplay.actualIntervals.map(\.executionID)
            == [id(56), id(57), id(59)])
        #expect(beforeReplay.actualIntervals.map(\.startedAt)
            == [date(100), date(120), date(150)])
        #expect(beforeReplay.actualIntervals.map(\.endedAt)
            == [date(120), date(150), date(180)])
        #expect(beforeReplay.actualIntervals.compactMap(\.plannedOccurrenceID)
            == [plan.occurrenceID, plan.occurrenceID])
        #expect(beforeReplay.actualIntervals.first == closedFocus)
        #expect(beforeReplay.plannedOccurrences == [plan])
        #expect(beforeReplay.runtime?.activeExecutionID == nil)
        #expect(try reopened.transitionActual(rest) == restResult)
        #expect(try reopened.transitionActual(reentry) == result)
        #expect(try reopened.loadSnapshot() == beforeReplay)
        #expect(throws: M3DataRepositoryError.duplicateOperationID) {
            try reopened.transitionActual(M3ActualTransition(
                operationID: id(60), at: date(190), start: reentry.start
            ))
        }
        #expect(try reopened.loadSnapshot() == beforeReplay)
        try reopened.validate()
        #expect(CoreDataM3DataRepository.schemaVersion == 2)
    }

    @Test("same-occurrence segments may touch but overlapping snapshots roll back")
    func sameOccurrenceOverlapStillRejected() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let plan = planned(id: id(54), start: 60, end: 240)
        let runtime = M3RuntimeState(
            deviceID: id(55),
            configuration: try validConfigurationData(),
            session: nil, onboarding: nil, activeExecutionID: nil
        )
        let document = try planDocument(
            id: plan.occurrenceID, startMinute: 1, endMinute: 4
        )
        func snapshot(secondStart: TimeInterval) -> M3DataSnapshot {
            M3DataSnapshot(
                plannedOccurrences: [plan],
                actualIntervals: [
                    M3ActualInterval(
                        executionID: id(56), kind: .focus,
                        startedAt: date(100), endedAt: date(120),
                        plannedOccurrenceID: plan.occurrenceID
                    ),
                    M3ActualInterval(
                        executionID: id(57), kind: .focus,
                        startedAt: date(secondStart), endedAt: date(180),
                        plannedOccurrenceID: plan.occurrenceID
                    ),
                ],
                runtime: runtime, quarantine: [], planDocuments: [document]
            )
        }
        let valid = snapshot(secondStart: 120)
        try repository.install(valid)
        #expect(throws: M3DataRepositoryError.actualOverlap) {
            try repository.install(snapshot(secondStart: 119))
        }
        #expect(try repository.loadSnapshot() == valid)
        try repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        #expect(try reopened.loadSnapshot() == valid)
    }

    @Test("compatibility saves cannot rewrite completed Actual facts")
    func completedActualIsImmutable() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let original = completedSessionSnapshot(
            executionID: id(60),
            startedAt: 100,
            endedAt: 200,
            observedAt: 210
        )
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [],
            actualIntervals: [M3ActualInterval(
                executionID: id(60), kind: .focus,
                startedAt: date(100), endedAt: date(200),
                plannedOccurrenceID: nil,
                reasonCode: "compatibilitySession"
            )],
            runtime: M3RuntimeState(
                deviceID: id(61),
                configuration: try validConfigurationData(),
                session: try JSONEncoder().encode(original),
                onboarding: nil,
                activeExecutionID: nil
            ),
            quarantine: []
        ))
        let store = try M3SessionSnapshotStore(repository: repository)
        _ = try store.load()
        let mutated = completedSessionSnapshot(
            executionID: id(60),
            startedAt: 110,
            endedAt: 200,
            observedAt: 220
        )
        #expect(throws: M3DataRepositoryError.invalidActualInterval) {
            try store.save(mutated)
        }
        #expect(try repository.loadSnapshot().actualIntervals.first?.startedAt
            == date(100))
    }

    @Test("Unmanaged M3 startup preserves the original finite retention behavior")
    func startupRetentionPruningPersistsActualDeletion() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let persisted = retentionSessionSnapshot(
            completed: [
                (id(100), 86_400, 86_460),
                (id(101), 16_416_000, 16_416_060),
            ],
            policy: .thirtyDays,
            observedAt: 16_416_060
        )
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [],
            actualIntervals: try M3SessionSnapshotStore.actuals(from: persisted),
            runtime: M3RuntimeState(
                deviceID: id(102),
                configuration: try validConfigurationData(),
                session: try JSONEncoder().encode(persisted),
                onboarding: nil,
                activeExecutionID: nil
            ),
            quarantine: []
        ))
        let sessionStore = try M3SessionSnapshotStore(repository: repository)
        let launchReading = ClockReading(
            wallTime: date(17_280_000),
            continuousTime: ContinuousClockReading(
                scopeID: id(103), seconds: 1
            )
        )

        _ = try SessionPersistenceCoordinator.open(
            fileStore: sessionStore,
            initialState: persisted.state,
            launchReading: launchReading,
            timeZoneIdentifier: "GMT",
            makeID: { id(104) }
        )

        let actuals = try repository.loadSnapshot().actualIntervals
        #expect(actuals.map(\.executionID) == [id(101)])
        #expect(try sessionStore.load()?.state.historyRetentionPolicy == .thirtyDays)
    }

    @Test("Unmanaged M3 retention changes remove only newly expired Actual")
    func retentionPolicyChangePersistsActualDeletion() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let persisted = retentionSessionSnapshot(
            completed: [
                (id(105), 86_400, 86_460),
                (id(106), 16_416_000, 16_416_060),
            ],
            policy: .forever,
            observedAt: 16_416_060
        )
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [],
            actualIntervals: try M3SessionSnapshotStore.actuals(from: persisted),
            runtime: M3RuntimeState(
                deviceID: id(107),
                configuration: try validConfigurationData(),
                session: try JSONEncoder().encode(persisted),
                onboarding: nil,
                activeExecutionID: nil
            ),
            quarantine: []
        ))
        let sessionStore = try M3SessionSnapshotStore(repository: repository)
        let launchReading = ClockReading(
            wallTime: date(16_416_060),
            continuousTime: ContinuousClockReading(
                scopeID: id(108), seconds: 1
            )
        )
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: sessionStore,
            initialState: persisted.state,
            launchReading: launchReading,
            timeZoneIdentifier: "GMT",
            makeID: { id(109) }
        )
        let commandReading = ClockReading(
            wallTime: date(17_280_000),
            continuousTime: ContinuousClockReading(
                scopeID: id(108), seconds: 2
            )
        )

        _ = try await coordinator.process(SessionCommand(
            id: id(110), clock: commandReading, action: .setHistoryRetention(.thirtyDays)
        ))

        let actuals = try repository.loadSnapshot().actualIntervals
        #expect(actuals.map(\.executionID) == [id(106)])
        #expect(try sessionStore.load()?.state.historyRetentionPolicy == .thirtyDays)
    }

    @Test(
        "A kill before the first checkpoint after Focus Now or Rest Now still reopens",
        arguments: [IntentKind.focus, .timedRest]
    )
    func killBeforeFirstCheckpointReopens(kind: IntentKind) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let initial = emptySessionSnapshot(at: 1_000)
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [],
            actualIntervals: [],
            runtime: M3RuntimeState(
                deviceID: id(140),
                configuration: try validConfigurationData(),
                session: try JSONEncoder().encode(initial),
                onboarding: nil,
                activeExecutionID: nil
            ),
            quarantine: []
        ))
        func reading(_ seconds: TimeInterval, scope: Int) -> ClockReading {
            ClockReading(
                wallTime: date(seconds),
                continuousTime: ContinuousClockReading(
                    scopeID: id(scope), seconds: seconds
                )
            )
        }
        func launch(at seconds: TimeInterval, scope: Int) throws -> SessionPersistenceCoordinator {
            try SessionPersistenceCoordinator.open(
                fileStore: try M3SessionSnapshotStore(repository: repository),
                initialState: initial.state,
                launchReading: reading(seconds, scope: scope),
                timeZoneIdentifier: "GMT",
                makeID: UUID.init
            )
        }

        let first = try launch(at: 1_100, scope: 141)
        _ = try await first.process(SessionCommand(
            id: id(142),
            clock: reading(1_200, scope: 141),
            action: .startManualIntent(id: id(143), kind: kind, duration: 600)
        ))
        #expect(
            try repository.loadSnapshot().actualIntervals.map(\.executionID)
                == [id(143)]
        )

        // Nothing is saved between the start and the kill.
        let second = try launch(at: 1_230, scope: 144)
        #expect(second.launchState.activeIntent == nil)
        #expect(second.launchState.completedIntents.isEmpty)
        let recovered = try repository.loadSnapshot()
        #expect(recovered.actualIntervals.isEmpty)
        #expect(recovered.runtime?.activeExecutionID == nil)

        // The app goes on recording, and a later launch opens too.
        _ = try await second.process(SessionCommand(
            id: id(145),
            clock: reading(1_300, scope: 144),
            action: .startManualIntent(id: id(146), kind: kind, duration: 600)
        ))
        try await second.checkpoint(
            at: reading(1_360, scope: 144), timeZoneIdentifier: "GMT"
        )
        let third = try launch(at: 1_400, scope: 147)
        #expect(third.launchState.completedIntents.map(\.endedAt) == [date(1_360)])
        let actuals = try repository.loadSnapshot().actualIntervals
        #expect(actuals.map(\.executionID) == [id(146)])
        #expect(actuals.map(\.endedAt) == [date(1_360)])
    }

    @Test("An open Actual that was seen running cannot disappear from a save")
    func observedOpenActualCannotDisappear() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let persisted = activeSessionSnapshot(
            executionID: id(150), startedAt: 1_000, observedAt: 1_001
        )
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [],
            actualIntervals: try M3SessionSnapshotStore.actuals(from: persisted),
            runtime: M3RuntimeState(
                deviceID: id(151),
                configuration: try validConfigurationData(),
                session: try JSONEncoder().encode(persisted),
                onboarding: nil,
                activeExecutionID: id(150)
            ),
            quarantine: []
        ))
        let store = try M3SessionSnapshotStore(repository: repository)

        #expect(throws: M3DataRepositoryError.invalidActualInterval) {
            try store.save(emptySessionSnapshot(at: 1_100))
        }
        #expect(
            try repository.loadSnapshot().actualIntervals.map(\.executionID)
                == [id(150)]
        )
    }

    @Test("Unmanaged M3 retains the original clear semantics for an open compatibility Actual")
    func clearHistoryPersistsWithOpenActual() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let persisted = activeSessionSnapshot(
            executionID: id(119),
            startedAt: 1_000,
            observedAt: 1_100
        )
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [],
            actualIntervals: try M3SessionSnapshotStore.actuals(
                from: persisted
            ),
            runtime: M3RuntimeState(
                deviceID: id(120),
                configuration: try validConfigurationData(),
                session: try JSONEncoder().encode(persisted),
                onboarding: nil,
                activeExecutionID: id(119)
            ),
            quarantine: []
        ))
        let deletionReading = ClockReading(
            wallTime: date(1_200),
            continuousTime: ContinuousClockReading(
                scopeID: id(118), seconds: 1_200
            )
        )
        let reduction = SessionReducer.reduce(
            persisted.state,
            command: SessionCommand(
                id: id(121),
                clock: deletionReading,
                action: .deleteHistory(HistoryDeletionContext(
                    currentWorkWindow: nil,
                    newWorkdayInstanceID: id(122),
                    newLogicalWorkdayID: id(123)
                ))
            )
        )
        #expect(reduction.result == .applied)
        let sessionStore = try M3SessionSnapshotStore(repository: repository)
        _ = try sessionStore.load()

        try sessionStore.save(SessionSnapshot(
            state: reduction.state,
            lastDurableObservation: deletionReading,
            greatestTrustedWallTime: deletionReading.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "GMT"
        ))

        let stored = try repository.loadSnapshot()
        #expect(stored.actualIntervals.isEmpty)
        #expect(stored.runtime?.activeExecutionID == nil)
        let sessionData = try #require(stored.runtime?.session)
        let session = try JSONDecoder().decode(
            SessionSnapshot.self,
            from: sessionData
        )
        #expect(session.state.activeIntent == nil)
        #expect(session.state.historyDeletionAt == deletionReading.wallTime)
    }

    @Test("a normal compatibility save cannot remove an open Actual")
    func normalSaveCannotRemoveOpenActual() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let persisted = activeSessionSnapshot(
            executionID: id(134),
            startedAt: 1_000,
            observedAt: 1_100
        )
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [],
            actualIntervals: try M3SessionSnapshotStore.actuals(
                from: persisted
            ),
            runtime: M3RuntimeState(
                deviceID: id(135),
                configuration: try validConfigurationData(),
                session: try JSONEncoder().encode(persisted),
                onboarding: nil,
                activeExecutionID: id(134)
            ),
            quarantine: []
        ))
        let sessionStore = try M3SessionSnapshotStore(repository: repository)
        _ = try sessionStore.load()
        let replacement = emptySessionSnapshot(at: 1_200)

        #expect(throws: M3DataRepositoryError.invalidActualInterval) {
            try sessionStore.save(replacement)
        }
        #expect(
            try repository.loadSnapshot().actualIntervals.map(\.executionID)
                == [id(134)]
        )
    }

    @Test("Unmanaged M3 startup prunes typed-only Actual using the original retention scope")
    func startupRetentionPrunesTypedOnlyActual() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let persisted = retentionSessionSnapshot(
            completed: [],
            policy: .thirtyDays,
            observedAt: 16_416_060
        )
        let typedOnlyExpired = M3ActualInterval(
            executionID: id(125),
            kind: .focus,
            startedAt: date(86_400),
            endedAt: date(86_460),
            plannedOccurrenceID: nil,
            reasonCode: "nativeTransition"
        )
        let typedOnlyRetained = M3ActualInterval(
            executionID: id(124),
            kind: .focus,
            startedAt: date(16_416_000),
            endedAt: date(16_416_060),
            plannedOccurrenceID: nil,
            reasonCode: "nativeTransition"
        )
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [],
            actualIntervals: [typedOnlyExpired, typedOnlyRetained],
            runtime: M3RuntimeState(
                deviceID: id(126),
                configuration: try validConfigurationData(),
                session: try JSONEncoder().encode(persisted),
                onboarding: nil,
                activeExecutionID: nil
            ),
            quarantine: []
        ))
        let sessionStore = try M3SessionSnapshotStore(repository: repository)
        let launchReading = ClockReading(
            wallTime: date(17_280_000),
            continuousTime: ContinuousClockReading(
                scopeID: id(127), seconds: 1
            )
        )

        _ = try SessionPersistenceCoordinator.open(
            fileStore: sessionStore,
            initialState: persisted.state,
            launchReading: launchReading,
            timeZoneIdentifier: "GMT",
            makeID: { id(128) }
        )

        #expect(
            Set(try repository.loadSnapshot().actualIntervals.map(\.executionID))
                == [id(124)]
        )
    }

    @Test("Unmanaged M3 legacy clear removes typed-only Actual only through its cutoff")
    func clearHistoryUsesCutoffForTypedOnlyActual() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let persisted = emptySessionSnapshot(at: 2_000)
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [],
            actualIntervals: [
                M3ActualInterval(
                    executionID: id(129),
                    kind: .focus,
                    startedAt: date(1_000),
                    endedAt: date(1_100),
                    plannedOccurrenceID: nil,
                    reasonCode: "nativeTransition"
                ),
                M3ActualInterval(
                    executionID: id(136),
                    kind: .focus,
                    startedAt: date(2_200),
                    endedAt: date(2_300),
                    plannedOccurrenceID: nil,
                    reasonCode: "nativeTransition"
                ),
            ],
            runtime: M3RuntimeState(
                deviceID: id(130),
                configuration: try validConfigurationData(),
                session: try JSONEncoder().encode(persisted),
                onboarding: nil,
                activeExecutionID: nil
            ),
            quarantine: []
        ))
        let deletionReading = ClockReading(
            wallTime: date(2_100),
            continuousTime: ContinuousClockReading(
                scopeID: id(96), seconds: 2_100
            )
        )
        let reduction = SessionReducer.reduce(
            persisted.state,
            command: SessionCommand(
                id: id(131),
                clock: deletionReading,
                action: .deleteHistory(HistoryDeletionContext(
                    currentWorkWindow: nil,
                    newWorkdayInstanceID: id(132),
                    newLogicalWorkdayID: id(133)
                ))
            )
        )
        let sessionStore = try M3SessionSnapshotStore(repository: repository)
        _ = try sessionStore.load()

        try sessionStore.save(SessionSnapshot(
            state: reduction.state,
            lastDurableObservation: deletionReading,
            greatestTrustedWallTime: deletionReading.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "GMT"
        ))

        #expect(
            Set(try repository.loadSnapshot().actualIntervals.map(\.executionID))
                == [id(136)]
        )
    }

    @Test("a duplicate occurrence ID on another date rejects legacy snapshot installation")
    func crossDateDuplicateOccurrenceRollsBack() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        try installEmptyAuthority(in: repository, deviceID: id(111))
        let firstDate = SelectedDayPlanDate(year: 1970, month: 1, day: 1)
        let secondDate = SelectedDayPlanDate(year: 1970, month: 1, day: 2)
        let sharedID = id(112)
        try installLegacyPlan(
            in: repository,
            date: firstDate,
            blockID: sharedID,
            startMinute: 1,
            endMinute: 4,
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        let before = try repository.loadSnapshot()

        #expect(throws: M3DataRepositoryError.duplicatePlannedOccurrenceID) {
            try installLegacyPlan(
                in: repository,
                date: secondDate,
                blockID: sharedID,
                startMinute: 1,
                endMinute: 4,
                timeZone: TimeZone(secondsFromGMT: 0)!
            )
        }

        let after = try repository.loadSnapshot()
        #expect(after.planDocuments == before.planDocuments)
        #expect(after.plannedOccurrences == before.plannedOccurrences)
    }

    @Test("an absolute-time overlap on another date rejects legacy snapshot installation")
    func crossDateAbsoluteOverlapRollsBack() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let rules = Weekday.allCases.map { WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: true,
            localStartTime: .init(hour: 0, minute: 1), localEndTime: .init(hour: 0, minute: 0)) }
        let configuration = GentleLoopConfiguration(workdayRules: rules, routineCadence: .recommended, scheduleRules: [])
        try repository.install(.init(plannedOccurrences: [], actualIntervals: [],
            runtime: .init(deviceID: id(113), configuration: try JSONEncoder().encode(configuration),
                           session: nil, onboarding: nil, activeExecutionID: nil), quarantine: []))
        try installLegacyPlan(
            in: repository,
            date: SelectedDayPlanDate(year: 1970, month: 1, day: 1),
            blockID: id(114),
            startMinute: 1_380,
            endMinute: 1_440,
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        let before = try repository.loadSnapshot()

        #expect(throws: M3DataRepositoryError.plannedOverlap) {
            try installLegacyPlan(
                in: repository,
                date: SelectedDayPlanDate(year: 1970, month: 1, day: 2),
                blockID: id(115),
                startMinute: 480,
                endMinute: 540,
                timeZone: TimeZone(identifier: "Asia/Tokyo")!
            )
        }

        let after = try repository.loadSnapshot()
        #expect(after.planDocuments == before.planDocuments)
        #expect(after.plannedOccurrences == before.plannedOccurrences)
    }

    @Test("opening existing authority fully validates reminder documents")
    func existingAuthorityValidatesReminderDocumentsAtStartup() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        try installEmptyAuthority(in: repository, deviceID: id(116))
        let date = SelectedDayPlanDate(year: 1970, month: 1, day: 1)
        try installLegacyPlan(
            in: repository,
            date: date,
            blockID: id(117),
            startMinute: 1,
            endMinute: 4,
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        try repository.replaceReminderDocument(M3ReminderDocument(
            dateKey: date.storageKey,
            payload: Data("not-json".utf8)
        ))
        try repository.shutdown()

        #expect(throws: M3DataRepositoryError.invalidTypedPayload) {
            _ = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        }
    }

    @Test("reset atomically clears SQLite proposals and gates the CLI")
    func resetClearsProposalsAndGatesCLI() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let configuration = GentleLoopConfiguration.fresh(makeID: UUID.init)
        let onboarding = OnboardingProgress.fresh(
            configuration: configuration,
            launchAtLoginEnabled: false
        )
        let session = emptySessionSnapshot(at: 300)
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [],
            actualIntervals: [],
            runtime: M3RuntimeState(
                deviceID: id(62),
                configuration: try JSONEncoder().encode(configuration),
                session: try JSONEncoder().encode(session),
                onboarding: try JSONEncoder().encode(onboarding),
                activeExecutionID: nil
            ),
            quarantine: [],
            planProposals: [M3PlanProposalDocument(
                proposalID: id(63),
                payload: Data("proposal".utf8)
            )]
        ))
        _ = try ResetRecoveryCoordinator.begin(
            in: fixture.root,
            configuration: configuration,
            onboardingProgress: onboarding
        )
        #expect(throws: LocalPlanCommandEnvironmentError.resetInProgress) {
            try LocalPlanCommandEnvironment(
                dataStoreURL: fixture.root,
                selectedDate: SelectedDayPlanDate(
                    year: 1970, month: 1, day: 1
                )
            )
        }
        try repository.resetAuthority(
            configuration: try JSONEncoder().encode(configuration),
            onboarding: try JSONEncoder().encode(onboarding),
            session: try JSONEncoder().encode(session)
        )
        #expect(try repository.loadSnapshot().planProposals.isEmpty)
    }

    @Test("a live session writer persists immediately after an external reset")
    func sessionWriterAdoptsExternalResetRevision() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let configuration = GentleLoopConfiguration.fresh(makeID: UUID.init)
        let onboarding = OnboardingProgress.fresh(
            configuration: configuration,
            launchAtLoginEnabled: false
        )
        let initialSnapshot = emptySessionSnapshot(at: 300)
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [],
            actualIntervals: [],
            runtime: M3RuntimeState(
                deviceID: id(64),
                configuration: try JSONEncoder().encode(configuration),
                session: try JSONEncoder().encode(initialSnapshot),
                onboarding: try JSONEncoder().encode(onboarding),
                activeExecutionID: nil
            ),
            quarantine: []
        ))
        let launchReading = ClockReading(
            wallTime: date(301),
            continuousTime: ContinuousClockReading(
                scopeID: id(65), seconds: 301
            )
        )
        let coordinator = try SessionPersistenceCoordinator.open(
            fileStore: try M3SessionSnapshotStore(repository: repository),
            initialState: initialSnapshot.state,
            launchReading: launchReading,
            timeZoneIdentifier: "America/Vancouver",
            makeID: { id(66) }
        )
        let freshState = ResetRecoveryCoordinator.freshSessionState()
        let resetReading = ClockReading(
            wallTime: date(302),
            continuousTime: ContinuousClockReading(
                scopeID: id(65), seconds: 302
            )
        )
        let resetSnapshot = SessionSnapshot(
            state: freshState,
            lastDurableObservation: resetReading,
            greatestTrustedWallTime: resetReading.wallTime,
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        )
        let sessionRevision = try repository.resetAuthority(
            configuration: try JSONEncoder().encode(configuration),
            onboarding: try JSONEncoder().encode(onboarding),
            session: try JSONEncoder().encode(resetSnapshot)
        )
        try await coordinator.adoptExternalReset(
            to: freshState,
            at: resetReading,
            timeZoneIdentifier: "America/Vancouver",
            sessionRevision: sessionRevision
        )
        let checkpointReading = ClockReading(
            wallTime: date(303),
            continuousTime: ContinuousClockReading(
                scopeID: id(65), seconds: 303
            )
        )

        try await coordinator.checkpoint(
            at: checkpointReading,
            timeZoneIdentifier: "America/Vancouver"
        )

        let sessionData = try #require(
            repository.loadSnapshot().runtime?.session
        )
        let persisted = try JSONDecoder().decode(
            SessionSnapshot.self,
            from: sessionData
        )
        #expect(persisted.lastDurableObservation == checkpointReading)
    }

    @Test("clean legacy JSON migrates through a temporary store and preserves sources")
    func cleanLegacyMigration() throws {
        let fixture = try LegacyFixture.make()
        defer { fixture.remove() }

        let opened = try M3DataBootstrap.open(
            dataRootURL: fixture.root,
            now: date(1_000),
            fallbackTimeZone: TimeZone(identifier: "America/Vancouver")!,
            makeID: { id(80) }
        )

        #expect(opened.migration != nil)
        #expect(opened.migration?.quarantinedRecordCount == 0)
        #expect(FileManager.default.fileExists(atPath: fixture.configurationURL.path))
        #expect(FileManager.default.fileExists(
            atPath: opened.migration!.backupURL
                .appending(path: "configuration-v1.json").path
        ))
        let snapshot = try opened.repository.loadSnapshot()
        #expect(snapshot.plannedOccurrences.map(\.occurrenceID) == [id(70), id(75)])
        #expect(snapshot.actualIntervals.contains { $0.executionID == id(71) })
        #expect(snapshot.runtime?.activeExecutionID == id(71))
        #expect(snapshot.runtime?.configuration != nil)
        #expect(snapshot.runtime?.session != nil)
        let metadata = try opened.repository.loadStoreMetadata()
        #expect(metadata.schemaVersion == 2)
        #expect(metadata.legacyMigrationCompletedAt == date(1_000))
        #expect(metadata.legacyBackupPath == opened.migration?.backupURL.path)
        #expect(metadata.migrationSessionID != nil)
        try opened.repository.shutdown()

        let reopened = try M3DataBootstrap.open(
            dataRootURL: fixture.root,
            now: date(2_000),
            fallbackTimeZone: TimeZone(identifier: "America/Vancouver")!,
            makeID: { id(99) }
        )
        #expect(reopened.migration == nil)
        #expect(try reopened.repository.loadSnapshot() == snapshot)
        let backups = try FileManager.default.contentsOfDirectory(
            at: fixture.root.appending(path: "legacy-json-backups"),
            includingPropertiesForKeys: nil
        )
        #expect(backups.count == 1)
    }

    @Test("legacy JSON writers are rejected after atomic adoption")
    func legacyWritersStopAfterAdoption() throws {
        let fixture = try LegacyFixture.make()
        defer { fixture.remove() }
        _ = try M3DataBootstrap.open(
            dataRootURL: fixture.root,
            now: date(1_000),
            fallbackTimeZone: TimeZone(identifier: "America/Vancouver")!,
            makeID: UUID.init
        )

        #expect(throws: SelectedDayPlanStoreError.authoritySuperseded) {
            try FileSelectedDayPlanStore(
                rootURL: fixture.root.appending(path: "selected-day-plans-v1")
            ).replace(
                selectedPlan(id: id(101), startMinute: 10, endMinute: 20),
                expectedRevision: 0
            )
        }
        #expect(throws: SelectedDayPlanStoreError.authoritySuperseded) {
            try FileSessionSnapshotStore(url: fixture.sessionURL).save(
                emptySessionSnapshot(at: 300)
            )
        }
        #expect(throws: SelectedDayPlanStoreError.authoritySuperseded) {
            try FileGentleLoopConfigurationStore(
                url: fixture.configurationURL
            ).save(validConfiguration())
        }
    }

    @Test("migration never substitutes an older configuration backup for a corrupt current file")
    func corruptCurrentConfigurationDoesNotFallback() throws {
        let fixture = try LegacyFixture.make()
        defer { fixture.remove() }
        var replacement = validConfiguration()
        replacement.routineCadence = RoutineCadence(
            focusDuration: 45 * 60,
            shortRestDuration: 8 * 60,
            longRestDuration: 18 * 60,
            longRestAfterFocusCount: 4,
            headsUpDuration: 30
        )
        try FileGentleLoopConfigurationStore(
            url: fixture.configurationURL
        ).save(replacement)
        try Data("{broken".utf8).write(
            to: fixture.configurationURL,
            options: .atomic
        )

        #expect(throws: M3DataBootstrapError
            .criticalLegacyData("configuration")) {
            try M3DataBootstrap.open(
                dataRootURL: fixture.root,
                now: date(1_001),
                fallbackTimeZone: TimeZone(identifier: "America/Vancouver")!,
                makeID: UUID.init
            )
        }
    }

    @Test("migration never substitutes an older session backup for a corrupt current file")
    func corruptCurrentSessionDoesNotFallback() throws {
        let fixture = try LegacyFixture.make()
        defer { fixture.remove() }
        try FileSessionSnapshotStore(url: fixture.sessionURL).save(
            emptySessionSnapshot(at: 150)
        )
        try Data("{broken".utf8).write(
            to: fixture.sessionURL,
            options: .atomic
        )

        #expect(throws: M3DataBootstrapError.criticalLegacyData("runtime")) {
            try M3DataBootstrap.open(
                dataRootURL: fixture.root,
                now: date(1_001),
                fallbackTimeZone: TimeZone(identifier: "America/Vancouver")!,
                makeID: UUID.init
            )
        }
    }

    @Test("migration never substitutes an older plan backup for a corrupt current file")
    func corruptCurrentPlanDoesNotFallback() throws {
        let fixture = try LegacyFixture.make()
        defer { fixture.remove() }
        let root = fixture.root.appending(path: "selected-day-plans-v1")
        let store = FileSelectedDayPlanStore(rootURL: root)
        let current = try #require(try store.load(
            for: SelectedDayPlanDate(year: 1970, month: 1, day: 1)
        ))
        try store.replace(SelectedDayPlan(
            date: current.date,
            revision: 2,
            blocks: current.blocks,
            tombstonedBlockIDs: current.tombstonedBlockIDs
        ), expectedRevision: 1)
        try Data("{broken".utf8).write(
            to: root.appending(path: "selected-day-1970-01-01.json"),
            options: .atomic
        )

        #expect(throws: M3DataBootstrapError.criticalLegacyData("plan")) {
            try M3DataBootstrap.open(
                dataRootURL: fixture.root,
                now: date(1_001),
                fallbackTimeZone: TimeZone(identifier: "America/Vancouver")!,
                makeID: UUID.init
            )
        }
    }

    @Test("wall-time-only legacy import cannot manufacture evidenced UTC authority", arguments: ["current", "historical"])
    func evidencedLegacyImportFailsClosed(version: String) throws {
        let fixture = try LegacyFixture.make()
        defer { fixture.remove() }
        let planURL = fixture.root.appending(path: "selected-day-plans-v1/selected-day-1970-01-01.json")
        var envelope = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: planURL)) as? [String: Any])
        var plan = try #require(envelope["plan"] as? [String: Any])
        plan["resolutionEvidence"] = ["version": 1, "anchorTimeZoneIdentifier": "America/Vancouver",
            "timeZoneDatabaseVersion": version == "current" ? TimeZone.timeZoneDataVersion : "historical-database"]
        envelope["plan"] = plan
        let source = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
        try source.write(to: planURL, options: .atomic)
        let configuration = try Data(contentsOf: fixture.configurationURL)
        let session = try Data(contentsOf: fixture.sessionURL)
        #expect(throws: M3DataBootstrapError.criticalLegacyData("plan-resolution-context")) {
            try M3DataBootstrap.open(dataRootURL: fixture.root, now: date(1_001),
                fallbackTimeZone: TimeZone(identifier: "Asia/Tokyo")!, makeID: UUID.init)
        }
        #expect(try Data(contentsOf: planURL) == source)
        #expect(try Data(contentsOf: fixture.configurationURL) == configuration)
        #expect(try Data(contentsOf: fixture.sessionURL) == session)
        #expect(!FileManager.default.fileExists(atPath: fixture.storeURL.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appending(path: M3DataBootstrap.authorityMarkerFilename).path))
    }

    @Test("migration blocks plans outside the migrated Workday configuration")
    func planOutsideMigratedWorkdayBlocks() throws {
        let fixture = try LegacyFixture.make()
        defer { fixture.remove() }
        try FileGentleLoopConfigurationStore(
            url: fixture.configurationURL
        ).save(GentleLoopConfiguration.fresh(makeID: UUID.init))

        #expect(throws: M3DataBootstrapError.criticalLegacyData("plan")) {
            try M3DataBootstrap.open(
                dataRootURL: fixture.root,
                now: date(1_001),
                fallbackTimeZone: TimeZone(identifier: "America/Vancouver")!,
                makeID: UUID.init
            )
        }
    }

    @Test("malformed noncritical history is quarantined while critical runtime migrates")
    func malformedHistoryIsQuarantined() throws {
        let fixture = try LegacyFixture.make(malformedCompletedHistory: true)
        defer { fixture.remove() }

        let opened = try M3DataBootstrap.open(
            dataRootURL: fixture.root,
            now: date(1_001),
            fallbackTimeZone: TimeZone(identifier: "America/Vancouver")!,
            makeID: { id(81) }
        )

        #expect(opened.migration?.quarantinedRecordCount == 1)
        let snapshot = try opened.repository.loadSnapshot()
        #expect(snapshot.actualIntervals.count == 1)
        #expect(snapshot.actualIntervals[0].endedAt == nil)
        #expect(snapshot.actualIntervals[0].startedAt == date(100))
        #expect(snapshot.quarantine.count == 1)
    }

    @Test("zero-duration and overlapping completed history are quarantined")
    func invalidCompletedHistoryIsQuarantined() throws {
        for fixture in [
            try LegacyFixture.make(zeroDurationCompletedHistory: true),
            try LegacyFixture.make(overlappingCompletedHistory: true),
        ] {
            defer { fixture.remove() }
            let opened = try M3DataBootstrap.open(
                dataRootURL: fixture.root,
                now: date(1_001),
                fallbackTimeZone: TimeZone(identifier: "America/Vancouver")!,
                makeID: UUID.init
            )
            let snapshot = try opened.repository.loadSnapshot()
            #expect(snapshot.quarantine.count == 1)
            #expect(snapshot.actualIntervals.contains {
                $0.executionID == id(71) && $0.endedAt == nil
            })
        }
    }

    @Test("expired dangling reminder evidence is quarantined")
    func expiredDanglingReminderIsQuarantined() throws {
        let fixture = try LegacyFixture.make()
        defer { fixture.remove() }
        try replaceReminderWithDanglingFixture(in: fixture.root)

        let opened = try M3DataBootstrap.open(
            dataRootURL: fixture.root,
            now: date(200_000),
            fallbackTimeZone: TimeZone(identifier: "America/Vancouver")!,
            makeID: UUID.init
        )

        #expect(opened.migration?.quarantinedRecordCount == 1)
        #expect(try opened.repository.loadSnapshot().reminderDocuments.isEmpty)
    }

    @Test("current dangling reminder evidence blocks adoption")
    func currentDanglingReminderBlocksMigration() throws {
        let fixture = try LegacyFixture.make()
        defer { fixture.remove() }
        try replaceReminderWithDanglingFixture(in: fixture.root)

        #expect(throws: M3DataBootstrapError
            .criticalLegacyData("reminder-linkage")) {
            try M3DataBootstrap.open(
                dataRootURL: fixture.root,
                now: date(1_000),
                fallbackTimeZone: TimeZone(identifier: "America/Vancouver")!,
                makeID: UUID.init
            )
        }
    }

    @Test("critical migration failure blocks startup and preserves source plus backup")
    func criticalFailurePreservesSource() throws {
        let fixture = try LegacyFixture.make(corruptConfiguration: true)
        defer { fixture.remove() }

        #expect(throws: M3DataBootstrapError.criticalLegacyData("configuration")) {
            try M3DataBootstrap.open(
                dataRootURL: fixture.root,
                now: date(1_002),
                fallbackTimeZone: TimeZone(identifier: "America/Vancouver")!,
                makeID: { id(82) }
            )
        }

        #expect(FileManager.default.fileExists(atPath: fixture.configurationURL.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.storeURL.path))
        let backups = try FileManager.default.contentsOfDirectory(
            at: fixture.root.appending(path: "legacy-json-backups"),
            includingPropertiesForKeys: nil
        )
        #expect(backups.count == 1)
        #expect(FileManager.default.fileExists(
            atPath: backups[0].appending(path: "configuration-v1.json").path
        ))
    }

    #if DEBUG
    @Test("fault before atomic adoption rolls back the temporary store")
    func adoptionFailureRollsBack() throws {
        let fixture = try LegacyFixture.make()
        defer { fixture.remove() }

        #expect(throws: M3DataBootstrapError.injectedFailure) {
            try M3DataBootstrap.open(
                dataRootURL: fixture.root,
                now: date(1_003),
                fallbackTimeZone: TimeZone(identifier: "America/Vancouver")!,
                makeID: { id(83) },
                fault: .beforeAdoption
            )
        }

        #expect(FileManager.default.fileExists(atPath: fixture.sessionURL.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.storeURL.path))
        let leftovers = try FileManager.default.contentsOfDirectory(
            at: fixture.root,
            includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent.contains("migration-") }
        #expect(leftovers.isEmpty)
    }

    #endif

    @Test("a corrupt existing SQLite store never falls back to an empty database")
    func corruptExistingStoreBlocksStartup() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try Data("not sqlite".utf8).write(to: fixture.storeURL)

        #expect(throws: M3DataBootstrapError.authorityUnavailable) {
            try M3DataBootstrap.open(
                dataRootURL: fixture.root,
                now: date(1_004),
                fallbackTimeZone: .current,
                makeID: { id(84) }
            )
        }
        #expect(try Data(contentsOf: fixture.storeURL) == Data("not sqlite".utf8))
    }

    @Test("a missing adopted authority never resurrects legacy JSON")
    func missingAdoptedAuthorityBlocksLegacyReimport() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let opened = try M3DataBootstrap.open(
            dataRootURL: fixture.root,
            now: date(1_004),
            fallbackTimeZone: .current,
            makeID: UUID.init
        )
        try opened.repository.shutdown()
        try FileManager.default.removeItem(at: fixture.storeURL)
        try JSONEncoder().encode(validConfiguration()).write(
            to: fixture.root.appending(path: "configuration-v1.json"),
            options: .atomic
        )

        #expect(throws: M3DataBootstrapError.authorityUnavailable) {
            try M3DataBootstrap.open(
                dataRootURL: fixture.root,
                now: date(1_005), fallbackTimeZone: .current,
                makeID: UUID.init
            )
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.storeURL.path))
        #expect(FileManager.default.fileExists(atPath: fixture.root.appending(
            path: M3DataBootstrap.authorityMarkerFilename
        ).path))
    }

    @Test("migration preserves full authored plans and reminder evidence")
    func losslessPlanAndReminderMigration() throws {
        let fixture = try LegacyFixture.make()
        defer { fixture.remove() }

        let opened = try M3DataBootstrap.open(
            dataRootURL: fixture.root,
            now: date(1_005),
            fallbackTimeZone: TimeZone(identifier: "America/Vancouver")!,
            makeID: { id(85) }
        )
        let snapshot = try opened.repository.loadSnapshot()
        let planPayload = try #require(snapshot.planDocuments.first?.payload)
        let plan = try JSONDecoder().decode(SelectedDayPlan.self, from: planPayload)
        #expect(plan.blocks.first?.note == "legacy")
        #expect(plan.blocks.first?.startPolicyOverride == .automatic)
        #expect(plan.blocks.first?.askFirstGraceOverride == 120)
        #expect(plan.tombstonedBlockIDs == [id(74)])
        let reminderPayload = try #require(snapshot.reminderDocuments.first?.payload)
        let reminders = try JSONDecoder().decode(
            [SelectedDayPlanReminderOccurrence].self,
            from: reminderPayload
        )
        #expect(reminders.count == 1)
        #expect(reminders[0].phase == .pending)
    }

    @Test("legacy plans ending at midnight use the shared exclusive Workday endpoint during adoption")
    func midnightPlanMigration() throws {
        let fixture = try LegacyFixture.make()
        defer { fixture.remove() }
        let configuration = GentleLoopConfiguration(workdayRules: Weekday.allCases.map {
            WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: true,
                        localStartTime: .init(hour: 9, minute: 0), localEndTime: .init(hour: 0, minute: 0))
        }, routineCadence: .recommended, scheduleRules: [])
        // Existing configuration JSON can carry an overnight rule even though
        // the legacy authoring store currently prohibits writing one. Adoption
        // must interpret its midnight endpoint using the canonical converter.
        try JSONEncoder().encode(configuration).write(to: fixture.configurationURL)
        let planStore = FileSelectedDayPlanStore(rootURL: fixture.root.appending(path: "selected-day-plans-v1"))
        let day = SelectedDayPlanDate(year: 1970, month: 1, day: 1)
        let plan = SelectedDayPlan(date: day, revision: 2, blocks: [
            .init(id: id(70), kind: .focus, startMinute: 780, endMinute: 840, note: "Focus"),
            .init(id: id(75), kind: .rest, startMinute: 840, endMinute: 855, note: "Rest"),
            .init(id: id(76), kind: .focus, startMinute: 1_425, endMinute: 1_440, note: "End of day"),
        ])
        try planStore.replace(plan, expectedRevision: 1)
        try FileSelectedDayPlanReminderOccurrenceStore(rootURL: fixture.root.appending(path: "selected-day-reminder-occurrences-v1")).save(
            .init(date: day, planRevision: 2, sourceBlockID: id(70), nextBlockID: id(75), currentBlockID: id(70),
                  phase: .pending, transitionStatus: .pending, latestMinute: 840, reminderGraceMinutes: 5))
        let opened = try M3DataBootstrap.open(dataRootURL: fixture.root, now: date(1_005),
                                              fallbackTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: { id(85) })
        let saved = try M3SelectedDayPlanStore(repository: opened.repository, timeZone: TimeZone(secondsFromGMT: 0)!).load(for: day)
        #expect(saved?.blocks.last?.endMinute == 1_440)
        #expect(saved?.blocks == plan.blocks)
    }

    @Test("unknown current plan documents block migration")
    func unknownPlanDocumentBlocksMigration() throws {
        let fixture = try LegacyFixture.make()
        defer { fixture.remove() }
        try Data("unknown".utf8).write(to: fixture.root.appending(
            path: "selected-day-plans-v1/unclassified-current.json"
        ))

        #expect(throws: M3DataBootstrapError.criticalLegacyData("plan-manifest")) {
            try M3DataBootstrap.open(
                dataRootURL: fixture.root,
                now: date(1_006), fallbackTimeZone: .current,
                makeID: { id(86) }
            )
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.storeURL.path))
    }

    #if DEBUG
    @Test("post-adoption verification failure leaves migration retryable")
    func postAdoptionFailureIsRetryable() throws {
        let fixture = try LegacyFixture.make()
        defer { fixture.remove() }

        #expect(throws: M3DataBootstrapError.injectedFailure) {
            try M3DataBootstrap.open(
                dataRootURL: fixture.root,
                now: date(1_007), fallbackTimeZone: .current,
                makeID: { UUID() }, fault: .afterAdoption
            )
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.storeURL.path))
        let retry = try M3DataBootstrap.open(
            dataRootURL: fixture.root,
            now: date(1_008), fallbackTimeZone: .current,
            makeID: UUID.init
        )
        #expect(retry.migration != nil)
        #expect(try retry.repository.loadSnapshot().planDocuments.count == 1)
    }

    #endif

    @Test("two repository instances serialize the single active interval")
    func concurrentRepositoriesKeepOneActive() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        let second = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        try first.install(M3DataSnapshot(
            plannedOccurrences: [],
            actualIntervals: [],
            runtime: M3RuntimeState(
                deviceID: id(89), configuration: try validConfigurationData(), session: nil,
                onboarding: nil, activeExecutionID: nil
            ),
            quarantine: []
        ))

        async let firstSucceeded = attemptStart(
            repository: first, operationID: id(90), executionID: id(91)
        )
        async let secondSucceeded = attemptStart(
            repository: second, operationID: id(92), executionID: id(93)
        )
        let successes = await [firstSucceeded, secondSucceeded]

        #expect(successes.filter { $0 }.count == 1)
        let snapshot = try first.loadSnapshot()
        #expect(snapshot.actualIntervals.filter { $0.endedAt == nil }.count == 1)
    }

    @Test("two production session stores reject a stale runtime overwrite")
    func productionSessionCASRejectsStaleWriter() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let repository = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        let initial = emptySessionSnapshot(at: 600)
        try repository.install(M3DataSnapshot(
            plannedOccurrences: [], actualIntervals: [M3ActualInterval(
                executionID: id(97), kind: .focus,
                startedAt: date(500), endedAt: date(550),
                plannedOccurrenceID: nil
            )],
            runtime: M3RuntimeState(
                deviceID: id(94), configuration: try validConfigurationData(),
                session: try JSONEncoder().encode(initial), onboarding: nil,
                activeExecutionID: nil
            ),
            quarantine: []
        ))
        let first = try M3SessionSnapshotStore(repository: repository)
        let secondRepository = try CoreDataM3DataRepository.open(
            storeURL: fixture.storeURL
        )
        let second = try M3SessionSnapshotStore(repository: secondRepository)
        _ = try first.load()
        _ = try second.load()

        try first.save(emptySessionSnapshot(at: 601))
        #expect(throws: M3DataRepositoryError.staleRuntimeRevision) {
            try second.save(emptySessionSnapshot(at: 602))
        }
        #expect(try first.load()?.lastDurableObservation.wallTime == date(601))
        #expect(try repository.loadSnapshot().actualIntervals.contains {
            $0.executionID == id(97)
        })
    }

    @Test("live bootstrap and reset keep SQLite as the only plan authority")
    @MainActor
    func liveBootstrapResetAndRelaunchUseSQLite() async throws {
        let fixture = try LegacyFixture.make()
        defer { fixture.remove() }
        let reading = ClockReading(
            wallTime: date(1_100),
            continuousTime: ContinuousClockReading(scopeID: id(95), seconds: 1_100)
        )
        let bootstrap = try AppBootstrap.make(
            configuration: .live,
            liveClock: { reading },
            liveTimeZone: TimeZone(identifier: "America/Vancouver")!,
            liveDataStoreURL: fixture.root,
            liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(),
            makeID: UUID.init
        )
        #expect(try bootstrap.store.planCommandService?.load(
            for: SelectedDayPlanDate(year: 1970, month: 1, day: 1)
        ).blocks.first?.note == "legacy")

        let effects = await bootstrap.store.send(.resetGentleLoop)
        #expect(effects == [.openOnboarding])
        let authority = try CoreDataM3DataRepository.open(storeURL: fixture.storeURL)
        #expect(try authority.loadSnapshot().planDocuments.isEmpty)
        let relaunched = try AppBootstrap.make(
            configuration: .live,
            liveClock: { reading },
            liveTimeZone: TimeZone(identifier: "America/Vancouver")!,
            liveDataStoreURL: fixture.root,
            liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(),
            makeID: UUID.init
        )
        #expect(try relaunched.store.planCommandService?.load(
            for: SelectedDayPlanDate(year: 1970, month: 1, day: 1)
        ).blocks.isEmpty == true)
    }
}

private func attemptStart(
    repository: CoreDataM3DataRepository,
    operationID: UUID,
    executionID: UUID
) async -> Bool {
    (try? repository.transitionActual(M3ActualTransition(
        operationID: operationID,
        at: date(500),
        start: M3ActualStart(
            executionID: executionID,
            kind: .focus,
            plannedOccurrenceID: nil
        )
    ))) != nil
}

private func emptySessionSnapshot(at seconds: TimeInterval) -> SessionSnapshot {
    let reading = ClockReading(
        wallTime: date(seconds),
        continuousTime: ContinuousClockReading(scopeID: id(96), seconds: seconds)
    )
    return SessionSnapshot(
        state: SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        ),
        lastDurableObservation: reading,
        greatestTrustedWallTime: reading.wallTime,
        processLifecycle: .running,
        timeZoneIdentifier: "America/Vancouver"
    )
}

private func completedSessionSnapshot(
    executionID: UUID,
    startedAt: TimeInterval,
    endedAt: TimeInterval,
    observedAt: TimeInterval
) -> SessionSnapshot {
    let scopeID = id(98)
    let intent = Intent(
        id: executionID,
        kind: .focus,
        source: .manual,
        clockAnchor: IntentClockAnchor(
            wallStartedAt: date(startedAt),
            continuousStartedAt: ContinuousClockReading(
                scopeID: scopeID,
                seconds: startedAt
            ),
            plannedDuration: max(1, endedAt - startedAt)
        )
    )
    let reading = ClockReading(
        wallTime: date(observedAt),
        continuousTime: ContinuousClockReading(
            scopeID: scopeID,
            seconds: observedAt
        )
    )
    return SessionSnapshot(
        state: SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: [CompletedIntent(
                intent: intent,
                endedAt: date(endedAt),
                reason: .completed
            )],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        ),
        lastDurableObservation: reading,
        greatestTrustedWallTime: reading.wallTime,
        processLifecycle: .running,
        timeZoneIdentifier: "America/Vancouver"
    )
}

private func activeSessionSnapshot(
    executionID: UUID,
    startedAt: TimeInterval,
    observedAt: TimeInterval
) -> SessionSnapshot {
    let scopeID = id(118)
    let intent = Intent(
        id: executionID,
        kind: .focus,
        source: .manual,
        clockAnchor: IntentClockAnchor(
            wallStartedAt: date(startedAt),
            continuousStartedAt: ContinuousClockReading(
                scopeID: scopeID,
                seconds: startedAt
            ),
            plannedDuration: max(1, observedAt - startedAt + 3_600)
        )
    )
    let reading = ClockReading(
        wallTime: date(observedAt),
        continuousTime: ContinuousClockReading(
            scopeID: scopeID,
            seconds: observedAt
        )
    )
    return SessionSnapshot(
        state: SessionState(
            activeIntent: intent,
            automation: .running,
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        ),
        lastDurableObservation: reading,
        greatestTrustedWallTime: reading.wallTime,
        processLifecycle: .running,
        timeZoneIdentifier: "GMT"
    )
}

private func retentionSessionSnapshot(
    completed: [(id: UUID, startedAt: TimeInterval, endedAt: TimeInterval)],
    policy: HistoryRetentionPolicy,
    observedAt: TimeInterval
) -> SessionSnapshot {
    let scopeID = id(118)
    let completedIntents = completed.map { item in
        CompletedIntent(
            intent: Intent(
                id: item.id,
                kind: .focus,
                source: .manual,
                clockAnchor: IntentClockAnchor(
                    wallStartedAt: date(item.startedAt),
                    continuousStartedAt: ContinuousClockReading(
                        scopeID: scopeID,
                        seconds: item.startedAt
                    ),
                    plannedDuration: item.endedAt - item.startedAt
                )
            ),
            endedAt: date(item.endedAt),
            reason: .completed
        )
    }
    let reading = ClockReading(
        wallTime: date(observedAt),
        continuousTime: ContinuousClockReading(
            scopeID: scopeID, seconds: observedAt
        )
    )
    return SessionSnapshot(
        state: SessionState(
            activeIntent: nil,
            automation: .running,
            completedIntents: completedIntents,
            routineCompletedFocusCount: 0,
            routineCadenceSequence: 0,
            routineLogicalWorkdayID: nil,
            workdayInstances: [],
            currentWorkdayInstanceID: nil,
            pendingRoutineRest: nil,
            activeRoutineRest: nil,
            completedRoutineOccurrences: [],
            historyRetentionPolicy: policy,
            commandResultsByID: [:]
        ),
        lastDurableObservation: reading,
        greatestTrustedWallTime: reading.wallTime,
        processLifecycle: .running,
        timeZoneIdentifier: "GMT"
    )
}

private func installEmptyAuthority(
    in repository: CoreDataM3DataRepository,
    deviceID: UUID
) throws {
    try repository.install(M3DataSnapshot(
        plannedOccurrences: [],
        actualIntervals: [],
        runtime: M3RuntimeState(
            deviceID: deviceID,
            configuration: try validConfigurationData(),
            session: nil,
            onboarding: nil,
            activeExecutionID: nil
        ),
        quarantine: []
    ))
}

private func installLegacyPlan(
    in repository: CoreDataM3DataRepository,
    date planDate: SelectedDayPlanDate,
    blockID: UUID,
    startMinute: Int,
    endMinute: Int,
    timeZone: TimeZone
) throws {
    let plan = SelectedDayPlan(
        date: planDate,
        revision: 1,
        blocks: [SelectedDayPlanBlock(
            id: blockID,
            kind: .focus,
            startMinute: startMinute,
            endMinute: endMinute,
            note: "test"
        )]
    )
    let calendar = Calendar(identifier: .gregorian)
    func instant(minute: Int) -> Date {
        var calendar = calendar
        calendar.timeZone = timeZone
        if minute == 1_440 {
            let start = calendar.date(from: DateComponents(
                timeZone: timeZone,
                year: planDate.year,
                month: planDate.month,
                day: planDate.day
            ))!
            return calendar.date(byAdding: .day, value: 1, to: start)!
        }
        return calendar.date(from: DateComponents(
            timeZone: timeZone,
            year: planDate.year,
            month: planDate.month,
            day: planDate.day,
            hour: minute / 60,
            minute: minute % 60
        ))!
    }
    // This helper seeds pre-B01 legacy projections, including cross-zone
    // invalid inputs used to verify the unchanged snapshot validation boundary.
    let before = try repository.loadSnapshot()
    try repository.install(M3DataSnapshot(
        plannedOccurrences: before.plannedOccurrences + [M3PlannedOccurrence(
            occurrenceID: blockID, dateKey: planDate.storageKey, planRevision: plan.revision, kind: .focus,
            startsAt: instant(minute: startMinute), endsAt: instant(minute: endMinute),
            anchorTimeZoneIdentifier: timeZone.identifier)],
        actualIntervals: before.actualIntervals, runtime: before.runtime, quarantine: before.quarantine,
        planDocuments: before.planDocuments + [M3PlanDocument(dateKey: planDate.storageKey, payload: try JSONEncoder().encode(plan))],
        reminderDocuments: before.reminderDocuments, actionReceipts: before.actionReceipts,
        lifecycleIntervals: before.lifecycleIntervals, actionEvents: before.actionEvents,
        deviceIdentities: before.deviceIdentities, retentionState: before.retentionState, planProposals: before.planProposals
    ))
}

private func id(_ suffix: Int) -> UUID {
    UUID(uuidString: String(
        format: "00000000-0000-0000-0000-%012d", suffix
    ))!
}

private func date(_ seconds: TimeInterval) -> Date {
    Date(timeIntervalSince1970: seconds)
}

private func planned(
    id occurrenceID: UUID,
    start: TimeInterval,
    end: TimeInterval
) -> M3PlannedOccurrence {
    M3PlannedOccurrence(
        occurrenceID: occurrenceID,
        dateKey: "1970-01-01",
        planRevision: 1,
        kind: .focus,
        startsAt: date(start),
        endsAt: date(end),
        anchorTimeZoneIdentifier: "GMT"
    )
}

private func selectedPlan(
    id blockID: UUID,
    startMinute: Int,
    endMinute: Int
) -> SelectedDayPlan {
    SelectedDayPlan(
        date: SelectedDayPlanDate(year: 1970, month: 1, day: 1),
        revision: 1,
        blocks: [SelectedDayPlanBlock(
            id: blockID,
            kind: .focus,
            startMinute: startMinute,
            endMinute: endMinute,
            note: "test"
        )]
    )
}

private func planDocument(
    id blockID: UUID,
    startMinute: Int,
    endMinute: Int
) throws -> M3PlanDocument {
    M3PlanDocument(
        dateKey: "1970-01-01",
        payload: try JSONEncoder().encode(selectedPlan(
            id: blockID,
            startMinute: startMinute,
            endMinute: endMinute
        ))
    )
}

private func validConfigurationData(anchor: TimeZone? = nil) throws -> Data {
    var configuration = validConfiguration()
    if let anchor {
        configuration.workdayCalendar = .init(anchorTimeZoneIdentifier: anchor.identifier, baselineRules: configuration.workdayRules)
    }
    return try JSONEncoder().encode(configuration)
}

private func validConfiguration() -> GentleLoopConfiguration {
    let rules = Weekday.allCases.map { weekday in
        WorkdayRule(
            id: UUID(),
            revision: 0,
            weekday: weekday,
            enabled: true,
            localStartTime: LocalTime(hour: 0, minute: 0),
            localEndTime: LocalTime(hour: 23, minute: 59)
        )
    }
    return GentleLoopConfiguration(
        workdayRules: rules,
        routineCadence: .recommended,
        scheduleRules: []
    )
}

private func replaceReminderWithDanglingFixture(in root: URL) throws {
    let reminderRoot = root.appending(
        path: "selected-day-reminder-occurrences-v1",
        directoryHint: .isDirectory
    )
    try FileManager.default.removeItem(at: reminderRoot)
    try FileSelectedDayPlanReminderOccurrenceStore(rootURL: reminderRoot).save(
        SelectedDayPlanReminderOccurrence(
            date: SelectedDayPlanDate(year: 1970, month: 1, day: 1),
            planRevision: 1,
            sourceBlockID: id(70),
            nextBlockID: id(999),
            currentBlockID: id(70),
            phase: .pending,
            transitionStatus: .pending,
            latestMinute: 3,
            reminderGraceMinutes: 5
        )
    )
}

private final class Fixture {
    let root: URL
    let storeURL: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "M3DataFoundationTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        storeURL = root.appending(path: "gentle-loop-v1.sqlite")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true
        )
    }

    func migrationFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains(".pre-v2-") && $0.pathExtension == "sqlite" }
            .sorted { $0.path < $1.path }
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private final class LegacyFixture {
    let root: URL
    let configurationURL: URL
    let sessionURL: URL
    let storeURL: URL

    private init(root: URL) {
        self.root = root
        configurationURL = root.appending(path: "configuration-v1.json")
        sessionURL = root.appending(path: "session-v1.json")
        storeURL = root.appending(path: "gentle-loop-v1.sqlite")
    }

    static func make(
        malformedCompletedHistory: Bool = false,
        corruptConfiguration: Bool = false,
        zeroDurationCompletedHistory: Bool = false,
        overlappingCompletedHistory: Bool = false
    ) throws -> LegacyFixture {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "M3LegacyFixture-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true
        )
        let fixture = LegacyFixture(root: root)
        if corruptConfiguration {
            try Data("{broken".utf8).write(to: fixture.configurationURL)
        } else {
            try FileGentleLoopConfigurationStore(
                url: fixture.configurationURL
            ).save(validConfiguration())
        }

        let plan = SelectedDayPlan(
            date: SelectedDayPlanDate(year: 1970, month: 1, day: 1),
            revision: 1,
            blocks: [
                SelectedDayPlanBlock(
                    id: id(70), kind: .focus,
                    startMinute: 1, endMinute: 4, note: "legacy",
                    startPolicyOverride: .automatic,
                    askFirstGraceOverride: 120
                ),
                SelectedDayPlanBlock(
                    id: id(75), kind: .rest,
                    startMinute: 4, endMinute: 8, note: "rest"
                ),
            ],
            tombstonedBlockIDs: [id(74)]
        )
        try FileSelectedDayPlanStore(
            rootURL: root.appending(path: "selected-day-plans-v1")
        ).replace(plan, expectedRevision: 0)
        try FileSelectedDayPlanReminderOccurrenceStore(
            rootURL: root.appending(path: "selected-day-reminder-occurrences-v1")
        ).save(SelectedDayPlanReminderOccurrence(
            date: plan.date,
            planRevision: plan.revision,
            sourceBlockID: id(70),
            nextBlockID: id(75),
            currentBlockID: id(70),
            phase: .pending,
            transitionStatus: .pending,
            latestMinute: 3,
            reminderGraceMinutes: 5
        ))

        let active = Intent(
            id: id(71),
            kind: .focus,
            source: .manual,
            clockAnchor: IntentClockAnchor(
                wallStartedAt: date(100),
                continuousStartedAt: ContinuousClockReading(
                    scopeID: id(72), seconds: 100
                ),
                plannedDuration: 600
            )
        )
        let completed = CompletedIntent(
            intent: Intent(
                id: id(73),
                kind: .focus,
                source: .manual,
                clockAnchor: IntentClockAnchor(
                    wallStartedAt: date(10),
                    continuousStartedAt: ContinuousClockReading(
                        scopeID: id(72), seconds: 10
                    ),
                    plannedDuration: 10
                )
            ),
            endedAt: date(zeroDurationCompletedHistory ? 10 : 20),
            reason: .completed
        )
        let overlapping = CompletedIntent(
            intent: Intent(
                id: id(76),
                kind: .timedRest,
                source: .manual,
                clockAnchor: IntentClockAnchor(
                    wallStartedAt: date(15),
                    continuousStartedAt: ContinuousClockReading(
                        scopeID: id(72), seconds: 15
                    ),
                    plannedDuration: 10
                )
            ),
            endedAt: date(25),
            reason: .completed
        )
        let state = SessionState(
            activeIntent: active,
            automation: .running,
            completedIntents: [completed]
                + (overlappingCompletedHistory ? [overlapping] : []),
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
        let snapshot = SessionSnapshot(
            state: state,
            lastDurableObservation: ClockReading(
                wallTime: date(101),
                continuousTime: ContinuousClockReading(
                    scopeID: id(72), seconds: 101
                )
            ),
            greatestTrustedWallTime: date(101),
            processLifecycle: .running,
            timeZoneIdentifier: "America/Vancouver"
        )
        try FileSessionSnapshotStore(url: fixture.sessionURL).save(snapshot)
        if malformedCompletedHistory {
            var root = try #require(
                JSONSerialization.jsonObject(
                    with: Data(contentsOf: fixture.sessionURL)
                ) as? [String: Any]
            )
            var state = try #require(root["state"] as? [String: Any])
            state["completedIntents"] = [["malformed": true]]
            root["state"] = state
            try JSONSerialization.data(withJSONObject: root)
                .write(to: fixture.sessionURL, options: .atomic)
        }
        return fixture
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
