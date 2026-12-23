import Foundation

import GentleLoopCore

/// A small local ledger for runtime-only reminder occurrences. Its single
/// interface lets the coordinator recover an already delivered transition
/// after relaunch without treating the authored selected-day plan as runtime
/// state.
public protocol SelectedDayPlanReminderOccurrenceStoring: Sendable {
    func load(
        for date: SelectedDayPlanDate
    ) throws -> [SelectedDayPlanReminderOccurrence]
    func save(_ occurrence: SelectedDayPlanReminderOccurrence) throws
}

public struct FileSelectedDayPlanReminderOccurrenceStore:
    SelectedDayPlanReminderOccurrenceStoring,
    Sendable
{
    struct Document: Codable {
        let schemaVersion: Int
        let occurrences: [SelectedDayPlanReminderOccurrence]
    }

    public let rootURL: URL

    public init(rootURL: URL) {
        self.rootURL = rootURL
    }

    public func load(
        for date: SelectedDayPlanDate
    ) throws -> [SelectedDayPlanReminderOccurrence] {
        try StorageRootAdmission.requireCall(at: rootURL.deletingLastPathComponent())
        let url = fileURL(for: date)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try Self.decodeDocument(from: Data(contentsOf: url)).occurrences
    }

    /// Shared byte codec only; loading retains its existing compatibility.
    /// Read-only retention inspection adds stricter evidence checks separately.
    static func decodeDocument(from data: Data) throws -> Document {
        let document = try JSONDecoder().decode(Document.self, from: data)
        guard document.schemaVersion == 1 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return document
    }

    public func save(_ occurrence: SelectedDayPlanReminderOccurrence) throws {
        try StorageRootAdmission.requireCall(at: rootURL.deletingLastPathComponent())
        try FileSelectedDayPlanStore.withAuthorityLock(
            at: rootURL.deletingLastPathComponent().appending(
                path: "selected-day-plans-v1",
                directoryHint: .isDirectory
            )
        ) {
            try saveUnderAuthorityLock(occurrence)
        }
    }

    private func saveUnderAuthorityLock(
        _ occurrence: SelectedDayPlanReminderOccurrence
    ) throws {
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        let url = fileURL(for: occurrence.date)
        var occurrences = try load(for: occurrence.date)
        occurrences.removeAll {
            $0.sourceBlockID == occurrence.sourceBlockID
                && $0.nextBlockID == occurrence.nextBlockID
        }
        occurrences.append(occurrence)
        let data = try JSONEncoder().encode(Document(
            schemaVersion: 1,
            occurrences: occurrences
        ))
        try data.write(to: url, options: .atomic)
    }

    private func fileURL(for date: SelectedDayPlanDate) -> URL {
        rootURL.appending(
            path: "reminder-occurrences-\(date.storageKey).json",
            directoryHint: .notDirectory
        )
    }
}
