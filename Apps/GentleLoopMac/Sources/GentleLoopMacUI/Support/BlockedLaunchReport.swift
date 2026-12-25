import Foundation

import GentleLoopCore

/// What the blocked launch says and saves when the data cannot be opened
/// safely. It only reads: nothing here creates, repairs or replaces data.
public struct BlockedLaunchReport: Equatable, Sendable {
    public static let title = "Gentle Loop could not open your data safely"
    public static let diagnosticsFilename = "gentle-loop-startup-diagnostics.txt"

    public let message: String
    /// Names no block, note, path or file content: only fixed file names,
    /// sizes, counts, versions and error codes.
    public let diagnostics: String

    public init(
        error: any Error,
        dataRootURL: URL,
        now: Date,
        timeZone: TimeZone,
        appVersion: String,
        systemVersion: String,
        locale: Locale = .current,
        fileManager: FileManager = .default
    ) {
        let backups = Self.backups(in: dataRootURL, fileManager: fileManager)
        message = """
            \(Self.reason(for: error)) Reminders and recording are stopped. Your data has been left as it is.

            \(Self.backupSummary(backups, timeZone: timeZone, locale: locale))

            Try Again runs the same safety check. It never replaces or clears your data.
            """

        let code = error as NSError
        var lines = [
            "Gentle Loop startup diagnostics",
            "Local only. Saved only by the user.",
            "created_utc: \(now.formatted(.iso8601))",
            "app_version: \(appVersion)",
            "macos_version: \(systemVersion)",
            "error: \(code.domain) \(code.code)",
        ]
        if let underlying = code.userInfo[NSUnderlyingErrorKey] as? NSError {
            lines.append("underlying_error: \(underlying.domain) \(underlying.code)")
        }
        for name in [
            M3DataBootstrap.storeFilename,
            M3DataBootstrap.storeFilename + "-wal",
            M3DataBootstrap.authorityMarkerFilename,
            M3DataBootstrap.failedAdoptionMarkerFilename,
        ] {
            let attributes = try? fileManager.attributesOfItem(
                atPath: dataRootURL.appending(path: name).path
            )
            let size = (attributes?[.size] as? NSNumber).map { "\($0) bytes" }
            lines.append("file \(name): \(size ?? "not found")")
        }
        lines.append("migration_backups: \(backups.count)")
        if let latest = backups.compactMap(\.date).max() {
            lines.append("latest_migration_backup_utc: \(latest.formatted(.iso8601))")
        }
        diagnostics = lines.joined(separator: "\n") + "\n"
    }

    private struct Backup {
        /// Nil when the folder's name does not carry a readable time.
        let date: Date?
    }

    private static func backups(in root: URL, fileManager: FileManager) -> [Backup] {
        let folder = root.appending(path: "legacy-json-backups", directoryHint: .isDirectory)
        let names = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { !$0.hasPrefix(".") }.map { Backup(date: backupDate($0)) }
    }

    /// Backup folders are named like `2026-09-18T18-00-00Z-<UUID>`.
    private static func backupDate(_ name: String) -> Date? {
        let parts = name.prefix(20).split(separator: "T")
        guard parts.count == 2, parts[1].hasSuffix("Z") else { return nil }
        let time = parts[1].replacing("-", with: ":")
        return try? Date("\(parts[0])T\(time)", strategy: .iso8601)
    }

    private static func reason(for error: any Error) -> String {
        switch error {
        case StorageRootAdmissionError.busy:
            "Another Gentle Loop process is still using the data."
        case M3DataBootstrapError.authorityUnavailable:
            "The saved data could not be verified."
        case M3DataBootstrapError.criticalLegacyData:
            "Data from an earlier version could not be verified."
        default:
            "The saved data could not be read safely."
        }
    }

    private static func backupSummary(
        _ backups: [Backup], timeZone: TimeZone, locale: Locale
    ) -> String {
        guard !backups.isEmpty else {
            return "No backup was found. It is not known whether any records are missing."
        }
        guard let latest = backups.compactMap(\.date).max() else {
            return "A backup is kept, but its date could not be read. It is not known whether any records are missing."
        }
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale)
        style.timeZone = timeZone
        return "The latest backup is from \(latest.formatted(style)) (\(timeZone.identifier)). It holds nothing recorded after that time. It is not known whether any records are missing."
    }
}
