import Foundation

import GentleLoopCore

public protocol GentleLoopConfigurationStoring: Sendable {
    func load() throws -> GentleLoopConfiguration?
    func save(_ configuration: GentleLoopConfiguration) throws
    /// Saves and returns exactly the configuration the store committed,
    /// including any authority it derived inside the write transaction. A
    /// caller adopts this value instead of a separate, fallible read-back.
    func saveCommitted(
        _ configuration: GentleLoopConfiguration
    ) throws -> GentleLoopConfiguration
    func replaceForReset(
        _ configuration: GentleLoopConfiguration
    ) throws
    /// What `saveCommitted` would commit now, without writing.
    func projectedCommit(
        _ configuration: GentleLoopConfiguration
    ) throws -> GentleLoopConfiguration
}

public extension GentleLoopConfigurationStoring {
    /// Stores that persist the supplied value unchanged commit exactly it.
    func saveCommitted(
        _ configuration: GentleLoopConfiguration
    ) throws -> GentleLoopConfiguration {
        try save(configuration)
        return configuration
    }

    func replaceForReset(
        _ configuration: GentleLoopConfiguration
    ) throws {
        try save(configuration)
    }

    func projectedCommit(
        _ configuration: GentleLoopConfiguration
    ) throws -> GentleLoopConfiguration {
        try configuration.validate()
        return configuration
    }
}

public enum GentleLoopConfigurationStoreError:
    Error,
    Equatable,
    Sendable
{
    case unsupportedSchemaVersion(Int)
    case invalidConfiguration
    case workdayWouldInvalidatePlan(SelectedDayPlanDate)
    case workdayConflicts([WorkdayPlanConflict])
    case staleRevision
    case unsupportedOvernightWorkday
}

public struct WorkdayPlanConflict: Equatable, Sendable, Identifiable {
    public let date: SelectedDayPlanDate
    public let blocks: [SelectedDayPlanBlock]
    public var id: SelectedDayPlanDate { date }
}

public struct FileGentleLoopConfigurationStore:
    GentleLoopConfigurationStoring,
    Sendable
{
    private struct VersionEnvelope: Decodable {
        let schemaVersion: Int
    }

    public let url: URL
    private let planAuthorityRootURL: URL?

    /// `planAuthorityRootURL` is supplied only by the live app. It makes
    /// Workday configuration writes serialize with selected-day plan commits.
    public init(url: URL, planAuthorityRootURL: URL? = nil) {
        self.url = url
        self.planAuthorityRootURL = planAuthorityRootURL
    }

    public func load() throws -> GentleLoopConfiguration? {
        try StorageRootAdmission.requireCall(at: url.deletingLastPathComponent())
        guard FileManager.default.fileExists(atPath: url.path) else {
            guard
                FileManager.default.fileExists(atPath: backupURL.path)
            else {
                return nil
            }
            return try loadConfiguration(at: backupURL)
        }
        do {
            return try loadConfiguration(at: url)
        } catch GentleLoopConfigurationStoreError
            .unsupportedSchemaVersion(let version)
        {
            throw GentleLoopConfigurationStoreError
                .unsupportedSchemaVersion(version)
        } catch let primaryError {
            guard
                FileManager.default.fileExists(atPath: backupURL.path)
            else {
                throw primaryError
            }
            do {
                return try loadConfiguration(at: backupURL)
            } catch {
                throw primaryError
            }
        }
    }

    private func loadConfiguration(
        at sourceURL: URL
    ) throws -> GentleLoopConfiguration {
        let data = try Data(contentsOf: sourceURL)
        return try Self.decodeConfiguration(from: data)
    }

    static func decodeConfiguration(
        from data: Data
    ) throws -> GentleLoopConfiguration {
        let envelope = try Self.decoder.decode(
            VersionEnvelope.self,
            from: data
        )
        guard
            envelope.schemaVersion >= 1,
            envelope.schemaVersion
                <= GentleLoopConfiguration.currentSchemaVersion
        else {
            throw GentleLoopConfigurationStoreError
                .unsupportedSchemaVersion(envelope.schemaVersion)
        }
        let configuration = try Self.decoder.decode(
            GentleLoopConfiguration.self,
            from: data
        )
        do {
            try configuration.validate()
        } catch {
            throw GentleLoopConfigurationStoreError.invalidConfiguration
        }
        return configuration
    }

    public func save(
        _ configuration: GentleLoopConfiguration
    ) throws {
        try StorageRootAdmission.requireCall(at: url.deletingLastPathComponent())
        let authorityRoot = planAuthorityRootURL
            ?? url.deletingLastPathComponent().appending(
                path: "selected-day-plans-v1",
                directoryHint: .isDirectory
            )
        _ = try validatedData(for: configuration)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileSelectedDayPlanStore.withAuthorityLock(at: authorityRoot) {
            if planAuthorityRootURL != nil,
               let current = try load(),
               !configuration.isValidSuccessor(of: current) {
                throw GentleLoopConfigurationStoreError.staleRevision
            }
            guard configuration.workdayRules.allSatisfy({ rule in
                !rule.enabled
                    || (rule.localStartTime.hour * 60 + rule.localStartTime.minute
                        < rule.localEndTime.hour * 60 + rule.localEndTime.minute)
            }) else {
                throw GentleLoopConfigurationStoreError
                    .unsupportedOvernightWorkday
            }
            if planAuthorityRootURL != nil {
                try FileSelectedDayPlanStore
                    .validatePersistedPlansUnderAuthorityLock(
                        at: authorityRoot
                    ) { plan in
                        do {
                            try plan.validate(within: workday(
                                for: plan.date,
                                in: configuration
                            ))
                        } catch {
                            throw GentleLoopConfigurationStoreError
                                .workdayWouldInvalidatePlan(plan.date)
                        }
                    }
            }
            try saveUncoordinated(configuration)
        }
    }

    private func workday(
        for date: SelectedDayPlanDate,
        in configuration: GentleLoopConfiguration
    ) throws -> SelectedDayPlanWorkday {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let concreteDate = calendar.date(from: DateComponents(
            timeZone: calendar.timeZone,
            year: date.year,
            month: date.month,
            day: date.day
        )), let weekday = Weekday(rawValue: calendar.component(
            .weekday,
            from: concreteDate
        )), let rule = configuration.workdayRules.first(where: {
            $0.weekday == weekday
        }) else {
            throw GentleLoopConfigurationStoreError.invalidConfiguration
        }
        return SelectedDayPlanWorkday(
            isEnabled: rule.enabled,
            startMinute: rule.localStartTime.hour * 60
                + rule.localStartTime.minute,
            endMinute: rule.localEndTime.hour * 60 + rule.localEndTime.minute
        )
    }

    private func saveUncoordinated(
        _ configuration: GentleLoopConfiguration
    ) throws {
        let data = try validatedData(for: configuration)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: url.path) {
            let priorData = try Data(contentsOf: url)
            let primaryIsValid: Bool
            do {
                _ = try Self.decodeConfiguration(from: priorData)
                primaryIsValid = true
            } catch GentleLoopConfigurationStoreError
                .unsupportedSchemaVersion(let version)
            {
                throw GentleLoopConfigurationStoreError
                    .unsupportedSchemaVersion(version)
            } catch is DecodingError {
                primaryIsValid = false
            } catch GentleLoopConfigurationStoreError
                .invalidConfiguration
            {
                primaryIsValid = false
            } catch {
                throw error
            }
            if primaryIsValid {
                try priorData.write(
                    to: backupURL,
                    options: .atomic
                )
            }
        }
        try data.write(
            to: url,
            options: .atomic
        )
    }

    public func replaceForReset(
        _ configuration: GentleLoopConfiguration
    ) throws {
        try StorageRootAdmission.requireCall(at: url.deletingLastPathComponent())
        let data = try validatedData(for: configuration)
        let authorityRoot = url.deletingLastPathComponent().appending(
            path: "selected-day-plans-v1", directoryHint: .isDirectory
        ).standardizedFileURL
        // Reset may restore an older configuration, so it cannot use save's
        // successor/plan validation. It still needs the same legacy lease and
        // retirement guard as the other legacy reset stores. Never acquire
        // legacy under M3 authority or authorize this file through another root.
        guard !M3AuthorityLock.isHeldByCurrentThread,
              planAuthorityRootURL.map({ $0.standardizedFileURL.path == authorityRoot.path }) ?? true else {
            throw M3DataRepositoryError.storeUnavailable
        }
        try FileSelectedDayPlanStore.withAuthorityLock(at: authorityRoot) {
            try data.write(to: backupURL, options: .atomic)
            try data.write(to: url, options: .atomic)
        }
    }

    private func validatedData(
        for configuration: GentleLoopConfiguration
    ) throws -> Data {
        guard
            configuration.schemaVersion
                == GentleLoopConfiguration.currentSchemaVersion
        else {
            throw GentleLoopConfigurationStoreError
                .unsupportedSchemaVersion(configuration.schemaVersion)
        }
        do {
            try configuration.validate()
        } catch {
            throw GentleLoopConfigurationStoreError.invalidConfiguration
        }
        return try Self.encoder.encode(configuration)
    }

    private var backupURL: URL {
        url.deletingPathExtension()
            .appendingPathExtension("backup.json")
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static var decoder: JSONDecoder {
        JSONDecoder()
    }
}
