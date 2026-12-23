import Foundation

import GentleLoopCore

public protocol OnboardingProgressStoring: Sendable {
    func load() throws -> OnboardingProgress?
    func save(_ progress: OnboardingProgress) throws
    func replaceForReset(_ progress: OnboardingProgress) throws
}

public extension OnboardingProgressStoring {
    func replaceForReset(_ progress: OnboardingProgress) throws {
        try save(progress)
    }
}

public enum OnboardingProgressStoreError:
    Error,
    Equatable,
    Sendable
{
    case unsupportedSchema(Int)
    case invalidProgress
}

public struct FileOnboardingProgressStore:
    OnboardingProgressStoring,
    Sendable
{
    private struct VersionEnvelope: Decodable {
        let schemaVersion: Int
    }

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func load() throws -> OnboardingProgress? {
        try StorageRootAdmission.requireCall(at: url.deletingLastPathComponent())
        guard FileManager.default.fileExists(atPath: url.path) else {
            guard
                FileManager.default.fileExists(atPath: backupURL.path)
            else {
                return nil
            }
            return try loadProgress(at: backupURL)
        }
        do {
            return try loadProgress(at: url)
        } catch OnboardingProgressStoreError
            .unsupportedSchema(let version)
        {
            throw OnboardingProgressStoreError.unsupportedSchema(
                version
            )
        } catch let primaryError {
            guard
                FileManager.default.fileExists(atPath: backupURL.path)
            else {
                throw primaryError
            }
            do {
                return try loadProgress(at: backupURL)
            } catch {
                throw primaryError
            }
        }
    }

    private func loadProgress(
        at sourceURL: URL
    ) throws -> OnboardingProgress {
        try Self.decodeProgress(from: Data(contentsOf: sourceURL))
    }

    static func decodeProgress(from data: Data) throws -> OnboardingProgress {
        let envelope = try Self.decoder.decode(
            VersionEnvelope.self,
            from: data
        )
        guard
            envelope.schemaVersion
                == OnboardingProgress.currentSchemaVersion
        else {
            throw OnboardingProgressStoreError.unsupportedSchema(
                envelope.schemaVersion
            )
        }
        let progress = try Self.decoder.decode(
            OnboardingProgress.self,
            from: data
        )
        do {
            try progress.validate()
        } catch {
            throw OnboardingProgressStoreError.invalidProgress
        }
        return progress
    }

    public func save(_ progress: OnboardingProgress) throws {
        try StorageRootAdmission.requireCall(at: url.deletingLastPathComponent())
        try withLegacyAuthorityLock {
            try saveUnderAuthorityLock(progress)
        }
    }

    private func saveUnderAuthorityLock(
        _ progress: OnboardingProgress
    ) throws {
        do {
            try progress.validate()
        } catch {
            throw OnboardingProgressStoreError.invalidProgress
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: url.path) {
            let priorData = try Data(contentsOf: url)
            let primaryIsValid: Bool
            do {
                _ = try loadProgress(at: url)
                primaryIsValid = true
            } catch OnboardingProgressStoreError
                .unsupportedSchema(let version)
            {
                throw OnboardingProgressStoreError.unsupportedSchema(
                    version
                )
            } catch {
                primaryIsValid = false
            }
            if primaryIsValid {
                try priorData.write(to: backupURL, options: .atomic)
            }
        }
        try Self.encoder.encode(progress).write(
            to: url,
            options: .atomic
        )
    }

    public func replaceForReset(
        _ progress: OnboardingProgress
    ) throws {
        try StorageRootAdmission.requireCall(at: url.deletingLastPathComponent())
        try withLegacyAuthorityLock {
            try replaceForResetUnderAuthorityLock(progress)
        }
    }

    private func replaceForResetUnderAuthorityLock(
        _ progress: OnboardingProgress
    ) throws {
        do {
            try progress.validate()
        } catch {
            throw OnboardingProgressStoreError.invalidProgress
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try Self.encoder.encode(progress)
        try data.write(to: backupURL, options: .atomic)
        try data.write(to: url, options: .atomic)
    }

    private func withLegacyAuthorityLock<T>(
        _ body: () throws -> T
    ) throws -> T {
        try FileSelectedDayPlanStore.withAuthorityLock(
            at: url.deletingLastPathComponent().appending(
                path: "selected-day-plans-v1",
                directoryHint: .isDirectory
            ),
            body
        )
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
