import Foundation

/// Exact operation-owned temporary names, never a wildcard cleanup policy.
/// Initial publication additionally requires the outer history pending binding.
struct M3HistoryStaging: Codable, Equatable, Sendable {
    struct Action: Codable, Equatable, Sendable {
        let target: String
        let slot: String
    }
    let operationID: UUID
    let initial: String
    let journal: String
    let backup: String
    let actions: [Action]

    init(operationID: UUID, targets: [String]) {
        self.operationID = operationID
        let prefix = ".history-" + operationID.uuidString
        initial = prefix + "-initial.stage"
        journal = prefix + "-journal.stage"
        backup = prefix + "-backup.stage"
        actions = targets.sorted().map { target in
            let parent = (target as NSString).deletingLastPathComponent
            let name = prefix + "-" + M3HistoryFiles.digest(Data(target.utf8)) + ".stage"
            return Action(target: target, slot: parent.isEmpty ? name : parent + "/" + name)
        }
    }

    var paths: Set<String> { Set([initial, journal, backup] + actions.map(\.slot)) }

    func validate(operationID: UUID, targets: [String]) throws {
        guard self == Self(operationID: operationID, targets: targets),
              Set(targets).count == targets.count, paths.count == actions.count + 3 else {
            throw M3HistoryRetentionError.invalidManifest
        }
    }

    /// Classifier recognition carries no permission. Only the exact paths in
    /// a sealed admitted journal can later be checked or removed by its replay.
    static func recognizes(_ name: String) -> Bool {
        guard name.hasPrefix(".history-"), name.hasSuffix(".stage") else { return false }
        let body = String(name.dropFirst(9).dropLast(6))
        guard body.count >= 38, let id = UUID(uuidString: String(body.prefix(36))),
              String(body.prefix(37)) == id.uuidString + "-" else { return false }
        let tail = String(body.dropFirst(37))
        return ["initial", "journal", "backup"].contains(tail)
            || (M3HistoryCopyJournal.digest(tail) && tail == tail.lowercased())
    }
}
