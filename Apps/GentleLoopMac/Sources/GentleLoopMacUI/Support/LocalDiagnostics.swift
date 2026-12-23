import Foundation

import GentleLoopCore

public enum LocalDiagnosticCategory:
    String,
    Codable,
    Equatable,
    Sendable
{
    case lifecycle
    case session
    case schedule
    case entitlement
    case storeKit
    case presentation
    case performance
}

public enum LocalDiagnosticReason:
    String,
    Codable,
    Equatable,
    Sendable
{
    case launchRecovery
    case persistenceUnavailable
    case scheduleReconciliationFailed
    // Access and store reasons are no longer recorded. They stay so that
    // entries an earlier build saved still load.
    case accessRestricted
    case entitlementExpired
    case paidCapabilityRestored
    case verificationUnavailable
    case productsUnavailable
    case purchasePending
    case purchaseCancelled
    case purchaseFailed
    case purchaseVerified
    case restoreFailed
    case restoreCompleted
    case presentationStarted
    case presentationEnded
    case protectionOverridden
}

public enum LocalDiagnosticDurationBucket:
    String,
    Codable,
    Equatable,
    Sendable
{
    case underOneSecond
    case oneToFiveSeconds
    case overFiveSeconds
}

public enum LocalDiagnosticDisplayTopology:
    String,
    Codable,
    Equatable,
    Sendable
{
    case single
    case multiple
    case mirrored
    case unavailable
}

public struct LocalDiagnosticEvent:
    Equatable,
    Sendable
{
    public let category: LocalDiagnosticCategory
    public let reason: LocalDiagnosticReason
    public let storeKitError: StoreKitErrorCategory?
    public let durationBucket: LocalDiagnosticDurationBucket?
    public let displayTopology: LocalDiagnosticDisplayTopology?
    public let protectionConfidence: RoutineProtectionConfidence?

    public init(
        category: LocalDiagnosticCategory,
        reason: LocalDiagnosticReason,
        storeKitError: StoreKitErrorCategory? = nil,
        durationBucket: LocalDiagnosticDurationBucket? = nil,
        displayTopology: LocalDiagnosticDisplayTopology? = nil,
        protectionConfidence: RoutineProtectionConfidence? = nil
    ) {
        self.category = category
        self.reason = reason
        self.storeKitError = storeKitError
        self.durationBucket = durationBucket
        self.displayTopology = displayTopology
        self.protectionConfidence = protectionConfidence
    }
}

struct LocalDiagnosticEntry:
    Codable,
    Equatable,
    Sendable
{
    let dayBucket: String
    let category: LocalDiagnosticCategory
    let reason: LocalDiagnosticReason
    let storeKitError: StoreKitErrorCategory?
    let durationBucket: LocalDiagnosticDurationBucket?
    let displayTopology: LocalDiagnosticDisplayTopology?
    let protectionConfidence: RoutineProtectionConfidence?

    init(
        dayBucket: String,
        category: LocalDiagnosticCategory,
        reason: LocalDiagnosticReason,
        storeKitError: StoreKitErrorCategory? = nil,
        durationBucket: LocalDiagnosticDurationBucket? = nil,
        displayTopology: LocalDiagnosticDisplayTopology? = nil,
        protectionConfidence: RoutineProtectionConfidence? = nil
    ) {
        self.dayBucket = dayBucket
        self.category = category
        self.reason = reason
        self.storeKitError = storeKitError
        self.durationBucket = durationBucket
        self.displayTopology = displayTopology
        self.protectionConfidence = protectionConfidence
    }
}

protocol LocalDiagnosticsStoring: Sendable {
    func load() throws -> [LocalDiagnosticEntry]
    func save(_ entries: [LocalDiagnosticEntry]) throws
    func removeAll() throws
}

extension LocalDiagnosticsStoring {
    func removeAll() throws {
        try save([])
    }
}

struct FileLocalDiagnosticsStorage:
    LocalDiagnosticsStoring,
    Sendable
{
    let url: URL
    let admission: StorageRootAdmission?

    init(url: URL, admission: StorageRootAdmission? = nil) {
        self.url = url
        self.admission = admission
    }

    func load() throws -> [LocalDiagnosticEntry] {
        return try StorageRootAdmission.withCall(at: url.deletingLastPathComponent(), admission: admission,
                                                borrowing: try admission?.borrowedPermit()) { _ in
            guard FileManager.default.fileExists(atPath: url.path) else {
                return []
            }
            return try JSONDecoder().decode(
                [LocalDiagnosticEntry].self,
                from: Data(contentsOf: url)
            )

        }
    }

    func save(_ entries: [LocalDiagnosticEntry]) throws {
        return try StorageRootAdmission.withCall(at: url.deletingLastPathComponent(), admission: admission,
                                                borrowing: try admission?.borrowedPermit()) { _ in
            try M3AuxiliaryFileMutation.withLock(for: url) {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try encoder.encode(entries).write(to: url, options: .atomic)
            }

        }
    }

    func removeAll() throws {
        return try StorageRootAdmission.withCall(at: url.deletingLastPathComponent(), admission: admission,
                                                borrowing: try admission?.borrowedPermit()) { _ in
            guard FileManager.default.fileExists(atPath: url.path) else {
                return
            }
            try M3AuxiliaryFileMutation.withLock(for: url) {
                // Preserve a missing-file no-op, including a removal that won
                // before this writer obtained the lease.
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                try FileManager.default.removeItem(at: url)
            }

        }
    }
}

struct LocalDiagnosticsStore {
    private static let retentionDayCount = 7

    private let storage: any LocalDiagnosticsStoring

    init(storage: any LocalDiagnosticsStoring) {
        self.storage = storage
    }

    func storageAfterHistory(admission: StorageRootAdmission) -> any LocalDiagnosticsStoring {
        if let file = storage as? FileLocalDiagnosticsStorage {
            return FileLocalDiagnosticsStorage(url: file.url, admission: admission)
        }
        return storage
    }

    func record(
        _ event: LocalDiagnosticEvent,
        at date: Date
    ) throws {
        var entries = try retainedEntries(through: date)
        entries.append(
            LocalDiagnosticEntry(
                dayBucket: Self.dayBucket(for: date),
                category: event.category,
                reason: event.reason,
                storeKitError: event.storeKitError,
                durationBucket: event.durationBucket,
                displayTopology: event.displayTopology,
                protectionConfidence: event.protectionConfidence
            )
        )
        try storage.save(Self.sorted(entries))
    }

    func entries(through date: Date) throws
        -> [LocalDiagnosticEntry]
    {
        let retained = try retainedEntries(through: date)
        try storage.save(retained)
        return retained
    }

    func supportExport(through date: Date) throws -> String {
        let rows = try entries(through: date).map { entry in
            [
                entry.dayBucket,
                entry.category.rawValue,
                entry.reason.rawValue,
                entry.storeKitError?.rawValue ?? "",
                entry.durationBucket?.rawValue ?? "",
                entry.displayTopology?.rawValue ?? "",
                entry.protectionConfidence?.rawValue ?? "",
            ].joined(separator: ",")
        }
        return (
            [
                "Gentle Loop support diagnostics",
                "Local only. Previewed and saved only by the user.",
                "day_utc,category,reason,storekit_error,duration_bucket,display_topology,protection_confidence",
            ] + rows
        ).joined(separator: "\n") + "\n"
    }

    func removeAll() throws {
        try storage.removeAll()
    }

    func snapshotForReset() throws -> [LocalDiagnosticEntry] {
        try storage.load()
    }

    func restoreAfterFailedReset(
        _ entries: [LocalDiagnosticEntry]
    ) throws {
        try storage.save(entries)
    }

    private func retainedEntries(
        through date: Date
    ) throws -> [LocalDiagnosticEntry] {
        let cutoff = Self.cutoffDayBucket(through: date)
        return Self.sorted(
            try storage.load().filter {
                $0.dayBucket >= cutoff
                    && $0.dayBucket <= Self.dayBucket(for: date)
            }
        )
    }

    private static func sorted(
        _ entries: [LocalDiagnosticEntry]
    ) -> [LocalDiagnosticEntry] {
        entries.sorted {
            if $0.dayBucket != $1.dayBucket {
                return $0.dayBucket < $1.dayBucket
            }
            if $0.category.rawValue != $1.category.rawValue {
                return $0.category.rawValue < $1.category.rawValue
            }
            return $0.reason.rawValue < $1.reason.rawValue
        }
    }

    private static func cutoffDayBucket(through date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = calendar.startOfDay(for: date)
        let cutoff = calendar.date(
            byAdding: .day,
            value: -(retentionDayCount - 1),
            to: start
        ) ?? start
        return dayBucket(for: cutoff)
    }

    private static func dayBucket(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

public actor LocalDiagnostics {
    private var accepting = true
    private let store: LocalDiagnosticsStore
    private let now: @Sendable () -> Date

    init(
        storage: any LocalDiagnosticsStoring,
        now: @escaping @Sendable () -> Date
    ) {
        store = LocalDiagnosticsStore(storage: storage)
        self.now = now
    }

    func stopAndDrain() { accepting = false }
    func resumeUnchangedAfterHistory() { accepting = true }
    func successorAfterHistory(admission: StorageRootAdmission) -> LocalDiagnostics {
        LocalDiagnostics(storage: store.storageAfterHistory(admission: admission), now: now)
    }

    public func record(_ event: LocalDiagnosticEvent) {
        guard accepting else { return }
        try? store.record(event, at: now())
    }

    public func supportExportPreview() -> String {
        (
            try? store.supportExport(through: now())
        ) ?? [
            "Gentle Loop support diagnostics",
            "Local diagnostics are currently unavailable.",
            "",
        ].joined(separator: "\n")
    }

    public func removeAll() throws {
        guard accepting else { throw StorageRootAdmissionError.closed }
        try store.removeAll()
    }

    func snapshotForReset() throws -> [LocalDiagnosticEntry] {
        try store.snapshotForReset()
    }

    func restoreAfterFailedReset(
        _ entries: [LocalDiagnosticEntry]
    ) throws {
        guard accepting else { throw StorageRootAdmissionError.closed }
        try store.restoreAfterFailedReset(entries)
    }

    public static func volatile(
        now: @escaping @Sendable () -> Date
    ) -> LocalDiagnostics {
        LocalDiagnostics(
            storage: VolatileLocalDiagnosticsStorage(),
            now: now
        )
    }
}

private final class VolatileLocalDiagnosticsStorage:
    LocalDiagnosticsStoring,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var entries: [LocalDiagnosticEntry] = []

    func load() throws -> [LocalDiagnosticEntry] {
        lock.withLock {
            entries
        }
    }

    func save(_ entries: [LocalDiagnosticEntry]) throws {
        lock.withLock {
            self.entries = entries
        }
    }
}
