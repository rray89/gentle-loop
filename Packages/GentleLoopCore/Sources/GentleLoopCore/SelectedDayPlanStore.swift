import Darwin
import Foundation

/// The persistence seam for M2 selected-day plans. UI, CLI, and a future MCP
/// adapter must instead enter through `PlanCommandService`.
public protocol SelectedDayPlanStoring: Sendable {
    func load(
        for date: SelectedDayPlanDate
    ) throws -> SelectedDayPlan?
    /// Return only dates whose persisted plans differ from the caller's snapshot.
    func changedDates(comparedTo plans: [SelectedDayPlanDate: SelectedDayPlan]) throws -> Set<SelectedDayPlanDate>
    @discardableResult
    func replace(
        _ plan: SelectedDayPlan,
        expectedRevision: Int
    ) throws -> SelectedDayPlan
    /// Runs `validate` while this store's writer lock is held, then replaces
    /// the plan. The current effective plan is supplied from the same lock, so
    /// authorities can validate a complete replacement without a read/write
    /// time-of-check gap.
    @discardableResult
    func replace(
        _ plan: SelectedDayPlan,
        expectedRevision: Int,
        validating validate: @escaping @Sendable (SelectedDayPlan) throws -> Void
    ) throws -> SelectedDayPlan
    /// Returns exact restoration intent only after command validation succeeds
    /// under this same writer lock. Resolved stores retain the result through
    /// their authoring transaction; legacy stores need no elapsed exemption.
    @discardableResult
    func replace(
        _ plan: SelectedDayPlan,
        expectedRevision: Int,
        validatingRestoration validate: @escaping @Sendable (SelectedDayPlan) throws -> SelectedDayPlanValidatedRestoration?
    ) throws -> SelectedDayPlan
}

public extension SelectedDayPlanStoring {
    func changedDates(comparedTo plans: [SelectedDayPlanDate: SelectedDayPlan]) throws -> Set<SelectedDayPlanDate>
    {
        var changes: Set<SelectedDayPlanDate> = []
        for (date, previous) in plans {
            let current = try load(for: date) ?? .empty(for: date)
            if current != previous { changes.insert(date) }
        }
        return changes
    }

    @discardableResult
    func replace(
        _ plan: SelectedDayPlan,
        expectedRevision: Int,
        validatingRestoration validate: @escaping @Sendable (SelectedDayPlan) throws -> SelectedDayPlanValidatedRestoration?
    ) throws -> SelectedDayPlan {
        try replace(plan, expectedRevision: expectedRevision, validating: { current in
            _ = try validate(current)
        })
    }

    @discardableResult
    func replace(
        _ plan: SelectedDayPlan,
        expectedRevision: Int
    ) throws -> SelectedDayPlan {
        try replace(plan, expectedRevision: expectedRevision, validating: { _ in })
    }
}

public enum SelectedDayPlanStoreError: Error, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)
    case invalidPlan(SelectedDayPlanValidationError)
    case staleRevision(expected: Int, actual: Int)
    case lockFailure
    case resetStagingConflict
    case authoritySuperseded
}

/// A local, versioned JSON store with an independently recoverable document
/// per selected day. A write for one date cannot replace another date's plan.
public struct FileSelectedDayPlanStore: SelectedDayPlanStoring, Sendable {
    public static let currentSchemaVersion = 2

    private struct Document: Codable {
        let schemaVersion: Int
        let plan: SelectedDayPlan
    }

    public let rootURL: URL

    public init(rootURL: URL) {
        self.rootURL = rootURL
    }

    public func load(
        for date: SelectedDayPlanDate
    ) throws -> SelectedDayPlan? {
        try StorageRootAdmission.requireCall(at: rootURL.deletingLastPathComponent())
        let primaryURL = fileURL(for: date)
        guard FileManager.default.fileExists(atPath: primaryURL.path) else {
            guard FileManager.default.fileExists(atPath: backupURL(
                for: date
            ).path) else {
                return nil
            }
            return try loadPlan(at: backupURL(for: date), date: date)
        }
        do {
            return try loadPlan(at: primaryURL, date: date)
        } catch let primaryError {
            if case SelectedDayPlanStoreError.unsupportedSchemaVersion =
                primaryError
            {
                throw primaryError
            }
            if primaryError is SelectedDayPlanResolutionError {
                throw primaryError
            }
            let fallbackURL = backupURL(for: date)
            guard FileManager.default.fileExists(atPath: fallbackURL.path) else {
                throw primaryError
            }
            do {
                return try loadPlan(at: fallbackURL, date: date)
            } catch {
                throw primaryError
            }
        }
    }

    @discardableResult
    public func replace(
        _ plan: SelectedDayPlan,
        expectedRevision: Int,
        validating validate: @escaping @Sendable (SelectedDayPlan) throws -> Void
    ) throws -> SelectedDayPlan {
        try StorageRootAdmission.requireCall(at: rootURL.deletingLastPathComponent())
        do {
            try plan.validate()
        } catch let error as SelectedDayPlanValidationError {
            throw SelectedDayPlanStoreError.invalidPlan(error)
        }

        try FileManager.default.createDirectory(
            at: rootURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        return try Self.withExclusiveLock(at: rootURL) {
            try Self.requireLegacyAuthority(at: rootURL)
            guard !FileManager.default.fileExists(
                atPath: Self.resetStageURL(for: rootURL).path
            ) else {
                throw SelectedDayPlanStoreError.resetStagingConflict
            }
            try FileManager.default.createDirectory(
                at: rootURL,
                withIntermediateDirectories: true
            )
            let current = try load(for: plan.date)
                ?? .empty(for: plan.date)
            guard current.revision == expectedRevision else {
                throw SelectedDayPlanStoreError.staleRevision(
                    expected: expectedRevision,
                    actual: current.revision
                )
            }
            try validate(current)

            // A caller may deliberately validate an unchanged document. Keep
            // that path inside this same authority lock (including reset
            // staging), but do not manufacture a file/backup write.
            guard current != plan else { return current }
            guard current.resolutionEvidence == nil, plan.resolutionEvidence == nil else {
                throw SelectedDayPlanResolutionError.resolutionAuthorityRequired
            }

            let primaryURL = fileURL(for: plan.date)
            let backupURL = backupURL(for: plan.date)
            if FileManager.default.fileExists(atPath: primaryURL.path) {
                let priorData = try Data(contentsOf: primaryURL)
                if (try? Self.decodePlan(
                    from: priorData,
                    expectedDate: plan.date
                )) != nil {
                    try priorData.write(to: backupURL, options: .atomic)
                }
            }
            let document = Document(
                schemaVersion: Self.currentSchemaVersion,
                plan: plan
            )
            try Self.encoder.encode(document).write(
                to: primaryURL,
                options: .atomic
            )
            return plan
        }
    }

    /// Serializes a configuration write with selected-day-plan validation and
    /// commits for this root. The App target uses this for the persisted
    /// Workday configuration that constrains plan saves.
    public static func withAuthorityLock<T>(
        at rootURL: URL,
        _ operation: () throws -> T
    ) throws -> T {
        try StorageRootAdmission.requireCall(at: rootURL.deletingLastPathComponent())
        try FileManager.default.createDirectory(
            at: rootURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        return try withExclusiveLock(at: rootURL) {
            try requireLegacyAuthority(at: rootURL)
            return try operation()
        }
    }

    /// Validates every current primary selected-day document while the caller
    /// holds `withAuthorityLock(at:)` for this root. This keeps authorities
    /// that alter allowed plan boundaries from committing a configuration that
    /// already-invalid saved plans cannot satisfy. Backups are recovery data,
    /// not independently current plans.
    public static func validatePersistedPlansUnderAuthorityLock(
        at rootURL: URL,
        validating validate: (SelectedDayPlan) throws -> Void
    ) throws {
        try StorageRootAdmission.requireCall(at: rootURL.deletingLastPathComponent())
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: rootURL.path) else {
            return
        }
        let dates = Set(try fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: nil
        ).compactMap { date(fromDocumentURL: $0) })
        let store = FileSelectedDayPlanStore(rootURL: rootURL)
        for date in dates {
            // Match the load seam exactly: a valid primary wins, while a
            // recoverable backup becomes the effective plan only when its
            // primary is absent or unreadable.
            if let plan = try store.load(for: date) {
                try validate(plan)
            }
        }
    }

    private static func date(fromDocumentURL url: URL) -> SelectedDayPlanDate? {
        let name = url.lastPathComponent
        let suffix: String
        if name.hasSuffix(".backup.json") {
            suffix = ".backup.json"
        } else if name.hasSuffix(".json") {
            suffix = ".json"
        } else {
            return nil
        }
        let prefix = "selected-day-"
        guard name.hasPrefix(prefix) else { return nil }
        let key = String(name.dropFirst(prefix.count).dropLast(suffix.count))
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2])
        else {
            return nil
        }
        let date = SelectedDayPlanDate(year: year, month: month, day: day)
        return date.isValid ? date : nil
    }

    private func loadPlan(
        at url: URL,
        date: SelectedDayPlanDate
    ) throws -> SelectedDayPlan {
        try Self.decodePlan(
            from: Data(contentsOf: url),
            expectedDate: date
        )
    }

    public static func decodePlan(
        from data: Data,
        expectedDate: SelectedDayPlanDate
    ) throws -> SelectedDayPlan {
        let schemaVersion = try Self.decoder.decode(
            VersionEnvelope.self,
            from: data
        ).schemaVersion
        guard (1...Self.currentSchemaVersion).contains(schemaVersion) else {
            throw SelectedDayPlanStoreError.unsupportedSchemaVersion(
                schemaVersion
            )
        }
        let document = try Self.decoder.decode(Document.self, from: data)
        guard document.plan.date == expectedDate else {
            throw SelectedDayPlanStoreError.invalidPlan(.invalidDate)
        }
        do {
            try document.plan.validate()
        } catch let error as SelectedDayPlanValidationError {
            throw SelectedDayPlanStoreError.invalidPlan(error)
        }
        return document.plan
    }

    private func fileURL(for date: SelectedDayPlanDate) -> URL {
        rootURL.appending(
            path: "selected-day-\(date.storageKey).json",
            directoryHint: .notDirectory
        )
    }

    private func backupURL(for date: SelectedDayPlanDate) -> URL {
        fileURL(for: date).deletingPathExtension().appendingPathExtension(
            "backup.json"
        )
    }

    /// Creates the reset sentinel, then atomically moves any live plan
    /// directory inside it. Even an empty store receives the sentinel so a
    /// concurrent save cannot create plan data in the middle of a reset.
    @discardableResult
    public static func stageForReset(at rootURL: URL, admission: StorageRootAdmission? = nil) throws -> Bool {
        return try StorageRootAdmission.withCall(at: rootURL.deletingLastPathComponent(), admission: admission,
                                                borrowing: try admission?.borrowedPermit()) { _ in
            let fileManager = FileManager.default
            try fileManager.createDirectory(
                at: rootURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            return try withExclusiveLock(at: rootURL) {
                let stageURL = resetStageURL(for: rootURL)
                if fileManager.fileExists(atPath: stageURL.path) {
                    let stagedPlans = stagedPlansURL(in: stageURL)
                    if fileManager.fileExists(atPath: rootURL.path) {
                        // A prior process can stop after creating the sentinel but
                        // before its atomic move. Resume that exact stage instead
                        // of leaving recovery permanently conflicted.
                        guard !fileManager.fileExists(atPath: stagedPlans.path) else {
                            throw SelectedDayPlanStoreError.resetStagingConflict
                        }
                        try fileManager.moveItem(at: rootURL, to: stagedPlans)
                        return true
                    }
                    // Recovery may resume after a process stopped just after the
                    // selected-day phase. The sentinel already protects writes.
                    return false
                }
                try fileManager.createDirectory(
                    at: stageURL,
                    withIntermediateDirectories: false
                )
                guard fileManager.fileExists(atPath: rootURL.path) else {
                    return false
                }
                try fileManager.moveItem(at: rootURL, to: stagedPlansURL(
                    in: stageURL
                ))
                return true
            }

        }
    }

    public static func restoreAfterFailedReset(at rootURL: URL, admission: StorageRootAdmission? = nil) throws {
        return try StorageRootAdmission.withCall(at: rootURL.deletingLastPathComponent(), admission: admission,
                                                borrowing: try admission?.borrowedPermit()) { _ in
            let fileManager = FileManager.default
            try withExclusiveLock(at: rootURL) {
                let stageURL = resetStageURL(for: rootURL)
                guard fileManager.fileExists(atPath: stageURL.path) else {
                    return
                }
                let stagedPlans = stagedPlansURL(in: stageURL)
                if fileManager.fileExists(atPath: stagedPlans.path) {
                    guard !fileManager.fileExists(atPath: rootURL.path) else {
                        throw SelectedDayPlanStoreError.resetStagingConflict
                    }
                    try fileManager.moveItem(at: stagedPlans, to: rootURL)
                }
                try fileManager.removeItem(at: stageURL)
            }

        }
    }

    public static func discardResetStage(at rootURL: URL, admission: StorageRootAdmission? = nil) throws {
        return try StorageRootAdmission.withCall(at: rootURL.deletingLastPathComponent(), admission: admission,
                                                borrowing: try admission?.borrowedPermit()) { _ in
            let fileManager = FileManager.default
            // A first launch has no Application Support directory or reset stage.
            // Treat that absence as a no-op, but still surface failures once the
            // parent exists and an orphaned stage must be removed.
            guard fileManager.fileExists(
                atPath: rootURL.deletingLastPathComponent().path
            ) else {
                return
            }
            try withExclusiveLock(at: rootURL) {
                let stageURL = resetStageURL(for: rootURL)
                guard fileManager.fileExists(atPath: stageURL.path) else {
                    return
                }
                try fileManager.removeItem(at: stageURL)
            }

        }
    }

    /// Commits a staged reset without reopening the plan store between the
    /// enclosing reset marker being completed and plan-data disposal. If
    /// disposal partially fails, the stage remains as a durable write block
    /// for bootstrap cleanup rather than being rolled back as intact data.
    public static func commitResetStage(
        at rootURL: URL,
        admission: StorageRootAdmission? = nil,
        completingResetMarker: () throws -> Void
    ) throws {
        return try StorageRootAdmission.withCall(at: rootURL.deletingLastPathComponent(), admission: admission,
                                                borrowing: try admission?.borrowedPermit()) { _ in
            let fileManager = FileManager.default
            try withExclusiveLock(at: rootURL) {
                let stageURL = resetStageURL(for: rootURL)
                guard fileManager.fileExists(atPath: stageURL.path) else {
                    return try completingResetMarker()
                }
                try completingResetMarker()
                try fileManager.removeItem(at: stageURL)
            }

        }
    }

    private static func withExclusiveLock<T>(
        at rootURL: URL,
        _ operation: () throws -> T
    ) throws -> T {
        try StorageRootAdmission.requireCall(at: rootURL.deletingLastPathComponent())
        return try StorageRootAdmission.withLowerLock(at: rootURL.deletingLastPathComponent()) {
            let descriptor = open(
                lockURL(for: rootURL).path,
                O_CREAT | O_RDWR,
                S_IRUSR | S_IWUSR
            )
            guard descriptor >= 0 else {
                throw SelectedDayPlanStoreError.lockFailure
            }
            defer { close(descriptor) }
            guard flock(descriptor, LOCK_EX) == 0 else {
                throw SelectedDayPlanStoreError.lockFailure
            }
            defer { flock(descriptor, LOCK_UN) }
            return try operation()

        }
    }

    private static func requireLegacyAuthority(at rootURL: URL) throws {
        let markerURL = rootURL.deletingLastPathComponent().appending(
            path: "gentle-loop-v1-authority.json",
            directoryHint: .notDirectory
        )
        guard !FileManager.default.fileExists(atPath: markerURL.path) else {
            throw SelectedDayPlanStoreError.authoritySuperseded
        }
    }

    private static func lockURL(for rootURL: URL) -> URL {
        rootURL.deletingLastPathComponent().appending(
            path: ".\(rootURL.lastPathComponent).lock",
            directoryHint: .notDirectory
        )
    }

    private static func resetStageURL(for rootURL: URL) -> URL {
        rootURL.deletingLastPathComponent().appending(
            path: ".\(rootURL.lastPathComponent).reset-stage",
            directoryHint: .isDirectory
        )
    }

    private static func stagedPlansURL(in stageURL: URL) -> URL {
        stageURL.appending(
            path: "plans",
            directoryHint: .isDirectory
        )
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static var decoder: JSONDecoder {
        JSONDecoder()
    }

    private struct VersionEnvelope: Decodable {
        let schemaVersion: Int
    }
}
