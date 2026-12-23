import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

/// The access file earlier builds kept.
@Suite("Entitlement persistence")
struct EntitlementPersistenceTests {
    @Test("A valid primary round trips without exposing it elsewhere")
    func roundTrip() throws {
        let fixture = Fixture()
        let store = FileEntitlementLedgerStore(url: fixture.url)
        try store.save(fixture.ledger)

        #expect(try store.load() == fixture.ledger)
    }

    @Test("A corrupt primary falls back to the last known good ledger")
    func backupFallback() throws {
        let fixture = Fixture()
        let store = FileEntitlementLedgerStore(url: fixture.url)
        try store.save(.empty)
        try store.save(fixture.ledger)
        try Data("not-json".utf8).write(
            to: fixture.url,
            options: .atomic
        )

        #expect(try store.load() == .empty)
    }

    @Test("A future schema is never overwritten or bypassed by backup")
    func futureSchemaStopsLoadAndSave() throws {
        let fixture = Fixture()
        let store = FileEntitlementLedgerStore(url: fixture.url)
        let future = Data(
            #"{"schemaVersion":999,"partitions":[]}"#.utf8
        )
        try FileManager.default.createDirectory(
            at: fixture.directory,
            withIntermediateDirectories: true
        )
        try future.write(to: fixture.url, options: .atomic)

        #expect(
            throws: EntitlementLedgerStoreError
                .unsupportedSchemaVersion(999)
        ) {
            try store.load()
        }
        #expect(
            throws: EntitlementLedgerStoreError
                .unsupportedSchemaVersion(999)
        ) {
            try store.save(fixture.ledger)
        }
        #expect(try Data(contentsOf: fixture.url) == future)
    }

    @Test("Reset empties an old access file and its backup, and never creates one")
    func resetClearsOnlyAnExistingFile() throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = FileEntitlementLedgerStore(url: fixture.url)

        try store.clearForReset()
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))

        try store.save(fixture.ledger)
        try store.save(fixture.ledger)
        try store.clearForReset()
        #expect(try store.load() == .empty)
        let backup = fixture.directory.appending(path: "entitlement-v1.backup.json")
        #expect(try FileEntitlementLedgerStore(url: backup).load() == .empty)
    }
}

private extension EntitlementPersistenceTests {
    struct Fixture {
        let directory: URL
        let url: URL
        let ledger: EntitlementLedger

        init() {
            directory = FileManager.default.temporaryDirectory
                .appending(
                    path: "gentle-loop-entitlement-\(UUID())",
                    directoryHint: .isDirectory
                )
            url = directory.appending(
                path: "entitlement-v1.json",
                directoryHint: .notDirectory
            )
            let partition = EntitlementPartitionID(
                environment: .sandbox,
                appTransactionID: "persistence-fixture"
            )
            ledger = EntitlementLedger(
                partitions: [
                    EntitlementPartitionRecord(
                        id: partition,
                        evidence: [
                            VerifiedEntitlementEvidence(
                                partitionID: partition,
                                transactionID: 1,
                                originalID: 1,
                                productID:
                                    EntitlementProduct.fullUnlock
                                        .productID,
                                originalPurchaseDate: Date(
                                    timeIntervalSince1970: 1_000
                                ),
                                purchaseDate: Date(
                                    timeIntervalSince1970: 1_000
                                ),
                                signedDate: Date(
                                    timeIntervalSince1970: 1_001
                                ),
                                revocationDate: nil,
                                ownership: .purchased,
                                digest: "digest"
                            ),
                        ],
                        fullUnlockResolvedAbsent: false,
                        lastVerifiedAt: Date(
                            timeIntervalSince1970: 1_001
                        )
                    ),
                ],
                greatestTrustedWallTime: Date(
                    timeIntervalSince1970: 1_001
                )
            )
        }
    }
}
