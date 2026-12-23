import Foundation

import GentleLoopCore

public enum EntitlementLedgerStoreError:
    Error,
    Equatable,
    Sendable
{
    case unsupportedSchemaVersion(Int)
    case invalidLedger
}

/// The access file earlier builds kept. The app only clears one it finds.
public struct FileEntitlementLedgerStore: Sendable {
    private struct VersionEnvelope: Decodable {
        let schemaVersion: Int
    }

    public let url: URL

    private let admission: StorageRootAdmission?
    public init(url: URL, admission: StorageRootAdmission? = nil) {
        self.url = url
        self.admission = admission
    }

    public func load() throws -> EntitlementLedger? {
        return try StorageRootAdmission.withCall(at: url.deletingLastPathComponent(), admission: admission,
                                                borrowing: try admission?.borrowedPermit()) { _ in
            guard FileManager.default.fileExists(atPath: url.path) else {
                guard
                    FileManager.default.fileExists(atPath: backupURL.path)
                else {
                    return nil
                }
                return try loadLedger(at: backupURL)
            }
            do {
                return try loadLedger(at: url)
            } catch EntitlementLedgerStoreError
                .unsupportedSchemaVersion(let version)
            {
                throw EntitlementLedgerStoreError
                    .unsupportedSchemaVersion(version)
            } catch let primaryError {
                guard
                    FileManager.default.fileExists(atPath: backupURL.path)
                else {
                    throw primaryError
                }
                do {
                    return try loadLedger(at: backupURL)
                } catch {
                    throw primaryError
                }
            }

        }
    }

    public func save(_ ledger: EntitlementLedger) throws {
        return try StorageRootAdmission.withCall(at: url.deletingLastPathComponent(), admission: admission,
                                                borrowing: try admission?.borrowedPermit()) { _ in
            let data = try validatedData(for: ledger)
            try M3AuxiliaryFileMutation.withLock(for: url) {
                try saveUnderAuthorityLock(data)
            }

        }
    }

    private func saveUnderAuthorityLock(_ data: Data) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                _ = try loadLedger(at: url)
                let prior = try Data(contentsOf: url)
                try prior.write(to: backupURL, options: .atomic)
            } catch EntitlementLedgerStoreError
                .unsupportedSchemaVersion(let version)
            {
                throw EntitlementLedgerStoreError
                    .unsupportedSchemaVersion(version)
            } catch {
                // A malformed primary never replaces a last-known-good backup.
            }
        }
        try data.write(to: url, options: .atomic)
    }

    /// Reset's step for this file: empties one an earlier build left, and
    /// never creates one.
    public func clearForReset() throws {
        guard [url, backupURL].contains(where: {
            FileManager.default.fileExists(atPath: $0.path)
        }) else {
            return
        }
        try replaceForReset(.empty)
    }

    public func replaceForReset(_ ledger: EntitlementLedger) throws {
        return try StorageRootAdmission.withCall(at: url.deletingLastPathComponent(), admission: admission,
                                                borrowing: try admission?.borrowedPermit()) { _ in
            let data = try validatedData(for: ledger)
            try M3AuxiliaryFileMutation.withLock(for: url) {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: backupURL, options: .atomic)
                try data.write(to: url, options: .atomic)
            }

        }
    }

    private func loadLedger(at sourceURL: URL) throws -> EntitlementLedger {
        let data = try Data(contentsOf: sourceURL)
        let envelope = try Self.decoder.decode(
            VersionEnvelope.self,
            from: data
        )
        guard
            envelope.schemaVersion
                == EntitlementLedger.currentSchemaVersion
        else {
            throw EntitlementLedgerStoreError
                .unsupportedSchemaVersion(envelope.schemaVersion)
        }
        let ledger = try Self.decoder.decode(
            EntitlementLedger.self,
            from: data
        )
        do {
            try EntitlementLedgerValidator.validate(ledger)
        } catch {
            throw EntitlementLedgerStoreError.invalidLedger
        }
        return ledger
    }

    private func validatedData(
        for ledger: EntitlementLedger
    ) throws -> Data {
        guard
            ledger.schemaVersion
                == EntitlementLedger.currentSchemaVersion
        else {
            throw EntitlementLedgerStoreError
                .unsupportedSchemaVersion(ledger.schemaVersion)
        }
        do {
            try EntitlementLedgerValidator.validate(ledger)
        } catch {
            throw EntitlementLedgerStoreError.invalidLedger
        }
        return try Self.encoder.encode(ledger)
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
