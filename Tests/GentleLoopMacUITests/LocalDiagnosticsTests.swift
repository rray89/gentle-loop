import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Local diagnostics")
struct LocalDiagnosticsTests {
    @Test("The rolling store retains only seven UTC day buckets")
    func retention() throws {
        let storage = MemoryDiagnosticsStorage(
            entries: [
                Self.entry(
                    day: "2026-07-22",
                    reason: .launchRecovery
                ),
                Self.entry(
                    day: "2026-07-23",
                    reason: .launchRecovery
                ),
            ]
        )
        let store = LocalDiagnosticsStore(storage: storage)

        try store.record(
            LocalDiagnosticEvent(
                category: .entitlement,
                reason: .accessRestricted
            ),
            at: Self.date("2026-07-29T16:00:00Z")
        )

        #expect(
            try store.entries(
                through: Self.date("2026-07-29T16:00:00Z")
            ).map(\.dayBucket)
                == ["2026-07-23", "2026-07-29"]
        )
    }

    @Test("Support export contains only coarse typed fields")
    func privacySafeExport() throws {
        let storage = MemoryDiagnosticsStorage()
        let store = LocalDiagnosticsStore(storage: storage)
        try store.record(
            LocalDiagnosticEvent(
                category: .storeKit,
                reason: .purchaseFailed,
                storeKitError: .network,
                durationBucket: .underOneSecond
            ),
            at: Self.date("2026-07-29T16:12:43Z")
        )

        let export = try store.supportExport(
            through: Self.date("2026-07-29T20:00:00Z")
        )

        #expect(export.contains("2026-07-29,storeKit,purchaseFailed,underOneSecond"))
        #expect(!export.contains("storekit_error"))
        #expect(!export.contains("16:12"))
        #expect(!export.contains("appTransactionID"))
        #expect(!export.contains("productID"))
        #expect(!export.contains("latitude"))
    }

    @Test("Protection overrides contain only coarse confidence")
    func protectionOverrideIsCoarse() throws {
        let storage = MemoryDiagnosticsStorage()
        let store = LocalDiagnosticsStore(storage: storage)
        try store.record(
            LocalDiagnosticEvent(
                category: .session,
                reason: .protectionOverridden,
                protectionConfidence: .blocked
            ),
            at: Self.date("2026-07-29T16:12:43Z")
        )

        let export = try store.supportExport(
            through: Self.date("2026-07-29T20:00:00Z")
        )

        #expect(
            export.contains(
                "session,protectionOverridden,,,blocked"
            )
        )
        #expect(!export.contains("bundle"))
        #expect(!export.contains("application"))
        #expect(!export.contains("detector"))
    }
}

private extension LocalDiagnosticsTests {
    final class MemoryDiagnosticsStorage:
        LocalDiagnosticsStoring,
        @unchecked Sendable
    {
        var entries: [LocalDiagnosticEntry]

        init(entries: [LocalDiagnosticEntry] = []) {
            self.entries = entries
        }

        func load() throws -> [LocalDiagnosticEntry] {
            entries
        }

        func save(_ entries: [LocalDiagnosticEntry]) throws {
            self.entries = entries
        }
    }

    static func entry(
        day: String,
        reason: LocalDiagnosticReason
    ) -> LocalDiagnosticEntry {
        LocalDiagnosticEntry(
            dayBucket: day,
            category: .lifecycle,
            reason: reason
        )
    }

    static func date(_ value: String) -> Date {
        ISO8601DateFormatter().date(from: value)!
    }
}
