import Foundation
import Testing

@testable import GentleLoopMacUI

@Suite("Blocked launch report")
struct BlockedLaunchReportTests {
    private func report(
        _ error: any Error = M3DataBootstrapError.authorityUnavailable, backups: [String] = []
    ) throws -> BlockedLaunchReport {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "blocked-launch-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("Private block title".utf8)
            .write(to: root.appending(path: M3DataBootstrap.storeFilename))
        for name in backups {
            try FileManager.default.createDirectory(
                at: root.appending(path: "legacy-json-backups/\(name)"),
                withIntermediateDirectories: true
            )
        }
        return BlockedLaunchReport(
            error: error, dataRootURL: root,
            now: Date(timeIntervalSince1970: 1_790_000_000),
            timeZone: try #require(TimeZone(identifier: "America/Vancouver")),
            appVersion: "1.0 (1)", systemVersion: "macOS 26",
            locale: Locale(identifier: "en_US")
        )
    }

    @Test("The latest backup is shown with its date, time and zone")
    func latestBackup() throws {
        let message = try report(backups: [
            "2026-09-18T18-00-00Z-\(UUID().uuidString)",
            "2026-08-01T10-00-00Z-\(UUID().uuidString)",
        ]).message
        #expect(message.contains("Sep 18, 2026"))
        #expect(message.contains("11:00"))
        #expect(message.contains("America/Vancouver"))
        #expect(message.contains("not known whether any records are missing"))
    }

    @Test("A missing backup or an unreadable date is stated, not guessed")
    func uncertainBackup() throws {
        #expect(try report().message.contains("No backup was found"))
        #expect(try report(backups: ["copy"]).message.contains("its date could not be read"))
    }

    @Test("Diagnostics carry codes and sizes, never content or paths")
    func diagnosticsStayPrivate() throws {
        let error = NSError(
            domain: NSCocoaErrorDomain, code: 259,
            userInfo: [
                NSFilePathErrorKey: "/private/secret-folder/store",
                NSLocalizedDescriptionKey: "Private description",
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: 13),
            ]
        )
        let text = try report(error, backups: ["2026-09-18T18-00-00Z-x"]).diagnostics
        #expect(text.contains("error: NSCocoaErrorDomain 259"))
        #expect(text.contains("underlying_error: NSPOSIXErrorDomain 13"))
        #expect(text.contains("\(M3DataBootstrap.storeFilename): 19 bytes"))
        #expect(text.contains("migration_backups: 1"))
        #expect(!text.contains("Private"))
        #expect(!text.contains("secret-folder"))
        #expect(!text.contains("blocked-launch-"))
    }
}
