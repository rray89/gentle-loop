import Foundation

/// Read-only observations, not a root capability. The opt-in descriptor reader
/// binds an already-open repository; it has no live caller and cannot establish
/// complete ownership or directory serialization. Synthetic tests also inject
/// metadata through this seam. Neither adapter can authorize a mutation.
protocol M3RetentionInventoryReading {
    func metadata(_ path: [String]) throws -> M3RetentionFileMetadata
    func children(_ path: [String]) throws -> [String]
    func contents(_ path: [String], maximumBytes: Int) throws -> Data
}

struct M3RetentionFileMetadata: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case regular, directory, symbolicLink, other }
    let kind: Kind
    let device: UInt64
    let inode: UInt64
    let links: UInt64
    let size: Int64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64
    let changedSeconds: Int64
    let changedNanoseconds: Int64
}

/// Candidate roles describe producer grammar, never ownership or permission to
/// remove a copy. Even a supported ordinary envelope must be preserved.
enum M3RetentionCopyRole: String, Codable, Sendable {
    case unknown, directory, authorityStore, legacyImportCandidate, schemaUpgradeCopy
    case failedAdoptionStore, sqliteCompanion, legacySession, configuration, onboarding
    case plan, proposal, reminderLedger, entitlement, diagnostics
    case authorityMarker, failedAdoptionMarker, lock, resetMarker, resetStage
    case retentionManifest, retentionBackup, retentionStage, copyCatalog, rootCoordination, fixtureArtifact
}

enum M3RetentionCopyIssue: String, Codable, Sendable {
    case unknownPath, symbolicLink, hardLink, nonRegular, wrongNodeKind, differentDevice
    case unreadableMetadata, unreadableDirectory, unreadableContent, invalidChildName
    case contentLimit, unsupportedPayload, payloadNotInspected, competingAdoption
    case competingSchemaMigration, competingReset, sqliteCompanion, orphanCompanion
    case authorityPairIncomplete, retentionEvidenceUnresolved, wrongEnvironment
    case changedDuringSample
}

enum M3RetentionCopyProof: String, Codable, Sendable {
    case rootAuthorityOwnership, serializedAuthoritySnapshot, copyProvenance
    case supportedPayloadEnvelope, nestedHistoryClassification, physicalStoreSnapshot
    case authorityAndRetentionWatermarks
}

struct M3RetentionCopyEntry: Codable, Equatable, Sendable {
    enum Payload: String, Codable, Sendable {
        case unknown, supportedPreservedData, supportedHistoryAndRuntime, coordination
    }
    let relativePath: String
    let metadata: M3RetentionFileMetadata?
    let role: M3RetentionCopyRole
    let payload: Payload
    let digest: String?
    let issues: [M3RetentionCopyIssue]
    let requiredProof: [M3RetentionCopyProof]
}

struct M3RetentionCopySample: Equatable, Sendable {
    let root: M3RetentionFileMetadata
    let entries: [M3RetentionCopyEntry]
    let fingerprint: String
    let issues: [M3RetentionCopyIssue]
    /// These deliberately remain outstanding even for an empty, stable tree.
    /// This sample cannot be promoted into a clear preview or deletion authority.
    let requiredProof: [M3RetentionCopyProof] = [.rootAuthorityOwnership, .serializedAuthoritySnapshot]
}

enum M3RetentionInventoryError: Error, Equatable { case unsafeRoot, staleSample }

/// Classification only. It neither opens a repository nor creates a lock,
/// sanitizes a payload, adopts a backup, or offers a ready-to-delete result.
enum M3RetentionCopyInventory {
    private enum Directory { case root, generations, legacy, plans, proposals, reminders, rootProtocol }
    private struct Match {
        let role: M3RetentionCopyRole
        var directory: Directory? = nil
        var date: String? = nil
        var proposalID: UUID? = nil
        var storeBase: String? = nil
    }
    private struct Observation: Codable, Equatable {
        let version: Int
        let root: M3RetentionFileMetadata
        let entries: [M3RetentionCopyEntry]
    }
    private static let maximumBytes = M3RetentionPayloadInspection.maximumBytes

    static func sample(using reader: any M3RetentionInventoryReading) throws -> M3RetentionCopySample {
        let first = try observe(reader), second = try observe(reader)
        return M3RetentionCopySample(root: second.root, entries: second.entries,
            fingerprint: try fingerprint(second), issues: first == second ? [] : [.changedDuringSample])
    }

    private final class SourceCapture {
        let reader: any M3RetentionSessionSourceReading
        let budget: M3RetentionPreviewBudget
        let retainedRoles: [M3RetentionCopyRole]
        var retaining = false
        var sources: [String: Data] = [:]
        init(reader: any M3RetentionSessionSourceReading, budget: M3RetentionPreviewBudget,
             retainedRoles: [M3RetentionCopyRole]) {
            self.reader = reader; self.budget = budget; self.retainedRoles = retainedRoles
        }
    }

    /// Same grammar, observations and fingerprint as `sample`; only the final
    /// pass retains exact legacy-session bytes. Any global/budget failure aborts
    /// immediately, including from within the ordinary per-entry error catches.
    static func sampleSessionSources(using reader: any M3RetentionSessionSourceReading,
                                    limits: M3RetentionPreviewLimits,
                                    retainedRoles: [M3RetentionCopyRole] = [.legacySession]) throws
        -> (sample: M3RetentionCopySample, sources: [String: Data]) {
        let capture = SourceCapture(reader: reader, budget: try .init(limits), retainedRoles: retainedRoles)
        let first = try observe(reader, capture: capture)
        capture.retaining = true
        let second = try observe(reader, capture: capture)
        guard first == second else { throw M3RetentionInventoryError.staleSample }
        return (.init(root: second.root, entries: second.entries,
            fingerprint: try fingerprint(second), issues: []), capture.sources)
    }

    /// Rechecks only the observed known-layout tree. Unknown directories are
    /// never traversed, always blocked, and cannot become covered proof.
    /// Stability across reads does not reserve files for a later operation.
    static func revalidate(_ sample: M3RetentionCopySample,
                           using reader: any M3RetentionInventoryReading) throws {
        let current = try self.sample(using: reader)
        guard sample.issues.isEmpty, current.issues.isEmpty,
              sample.fingerprint == current.fingerprint else { throw M3RetentionInventoryError.staleSample }
    }

    private static func fingerprint(_ value: Observation) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return M3HistoryFiles.digest(try encoder.encode(value))
    }

    private static func observe(_ reader: any M3RetentionInventoryReading, capture: SourceCapture? = nil) throws -> Observation {
        let root = try reader.metadata([])
        guard root.kind == .directory else { throw M3RetentionInventoryError.unsafeRoot }
        var entries: [M3RetentionCopyEntry] = []
        try visit([], directory: .root, root: root, reader: reader, entries: &entries, capture: capture)
        let hasStore = entries.contains { $0.relativePath == "gentle-loop-v1.sqlite" }
        let hasMarker = entries.contains { $0.relativePath == "gentle-loop-v1-authority.json" }
        if hasStore != hasMarker {
            entries.append(.init(relativePath: "", metadata: nil, role: .unknown, payload: .unknown,
                digest: nil, issues: [.authorityPairIncomplete], requiredProof: [.authorityAndRetentionWatermarks]))
        }
        return Observation(version: 1, root: root,
            entries: entries.sorted { $0.relativePath < $1.relativePath })
    }

    private static func visit(_ path: [String], directory: Directory, root: M3RetentionFileMetadata,
                              reader: any M3RetentionInventoryReading, entries: inout [M3RetentionCopyEntry],
                              capture: SourceCapture?) throws {
        let names: [String]
        do {
            if let capture { names = try capture.reader.children(path, budget: capture.budget) }
            else { names = try reader.children(path) }
        } catch let error as M3RetentionPreviewError where capture != nil { throw error }
        catch {
            if capture != nil { throw M3RetentionPreviewError.incompleteInventory }
            entries.append(.init(relativePath: path.joined(separator: "/"), metadata: nil,
                role: .directory, payload: .unknown, digest: nil, issues: [.unreadableDirectory], requiredProof: []))
            return
        }
        guard Set(names).count == names.count,
              names.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\0") }) else {
            if capture != nil { throw M3RetentionPreviewError.incompleteInventory }
            entries.append(.init(relativePath: path.joined(separator: "/"), metadata: nil,
                role: .directory, payload: .unknown, digest: nil, issues: [.invalidChildName], requiredProof: []))
            return
        }
        for name in names.sorted() {
            try capture?.budget.entry()
            let child = path + [name], match = match(name, in: directory)
            var issues = phaseIssues(match.role), proofs: [M3RetentionCopyProof] = [.copyProvenance]
            if match.role == .sqliteCompanion, let base = match.storeBase, !names.contains(base) {
                issues.append(.orphanCompanion)
            }
            let metadata: M3RetentionFileMetadata
            do { metadata = try reader.metadata(child) }
            catch {
                if capture != nil { throw M3RetentionPreviewError.incompleteInventory }
                entries.append(.init(relativePath: child.joined(separator: "/"), metadata: nil,
                    role: match.role, payload: .unknown, digest: nil,
                    issues: issues + [.unreadableMetadata], requiredProof: proofs))
                continue
            }
            var payload: M3RetentionCopyEntry.Payload = .unknown, digest: String?
            if metadata.kind == .symbolicLink { issues.append(.symbolicLink) }
            if metadata.kind == .regular && metadata.links != 1 { issues.append(.hardLink) }
            if metadata.kind == .other { issues.append(.nonRegular) }
            if metadata.device != root.device { issues.append(.differentDevice) }
            let expectsDirectory = match.directory != nil || match.role == .resetStage
            if match.role != .unknown && (metadata.kind == .directory) != expectsDirectory {
                issues.append(.wrongNodeKind)
            }
            let unsafe = metadata.kind == .symbolicLink || metadata.kind == .other
                || (metadata.kind == .regular && metadata.links != 1) || metadata.device != root.device
                || issues.contains(.wrongNodeKind)
            if !unsafe, let next = match.directory {
                try visit(child, directory: next, root: root, reader: reader, entries: &entries, capture: capture)
            } else if !unsafe, metadata.kind == .regular, match.role != .unknown {
                try capture?.budget.reserveRead(metadata.size)
                if metadata.size < 0 || metadata.size > maximumBytes {
                    issues.append(.contentLimit)
                } else {
                    do {
                        let bytes: Data
                        if let capture {
                            bytes = try capture.reader.contents(child, expectedSize: Int(metadata.size))
                        } else { bytes = try reader.contents(child, maximumBytes: maximumBytes) }
                        guard bytes.count <= maximumBytes, Int64(bytes.count) == metadata.size else {
                            if capture != nil { throw M3RetentionPreviewError.sourceMismatch }
                            throw M3RetentionInventoryError.staleSample
                        }
                        digest = M3HistoryFiles.digest(bytes)
                        if let capture, capture.retaining, capture.retainedRoles.contains(match.role) {
                            try capture.budget.retain(bytes.count)
                            capture.sources[child.joined(separator: "/")] = bytes
                        }
                        if let verified = try M3RetentionPayloadInspection.inspect(bytes, role: match.role,
                                date: match.date, proposalID: match.proposalID) {
                            payload = verified
                        } else {
                            issues.append(.payloadNotInspected)
                            proofs.append(.supportedPayloadEnvelope)
                        }
                    } catch let error as M3RetentionPreviewError where capture != nil { throw error }
                    catch M3RetentionPayloadInspection.Failure.unsupported {
                        issues.append(.unsupportedPayload); proofs.append(.supportedPayloadEnvelope)
                    } catch {
                        issues.append(.unreadableContent)
                    }
                }
            }
            if [.authorityStore, .legacyImportCandidate, .schemaUpgradeCopy, .failedAdoptionStore,
                .sqliteCompanion, .retentionBackup].contains(match.role) {
                proofs += [.physicalStoreSnapshot, .nestedHistoryClassification, .authorityAndRetentionWatermarks]
            } else if [.legacySession, .proposal, .reminderLedger].contains(match.role) {
                proofs.append(.nestedHistoryClassification)
            }
            entries.append(.init(relativePath: child.joined(separator: "/"), metadata: metadata,
                role: match.role, payload: payload, digest: digest, issues: issues, requiredProof: proofs))
        }
    }

    private static func phaseIssues(_ role: M3RetentionCopyRole) -> [M3RetentionCopyIssue] {
        switch role {
        case .unknown: [.unknownPath]
        case .legacyImportCandidate, .failedAdoptionStore, .failedAdoptionMarker: [.competingAdoption]
        case .schemaUpgradeCopy: [.competingSchemaMigration]
        case .resetMarker, .resetStage: [.competingReset]
        case .sqliteCompanion: [.sqliteCompanion]
        case .retentionBackup, .retentionManifest, .retentionStage, .copyCatalog, .rootCoordination: [.retentionEvidenceUnresolved]
        case .fixtureArtifact: [.wrongEnvironment]
        default: []
        }
    }

    private static func match(_ name: String, in directory: Directory) -> Match {
        if directory != .generations, directory != .rootProtocol, M3HistoryStaging.recognizes(name) { return Match(role: .retentionStage) }
        switch directory {
        case .root, .legacy:
            let legacy: [String: M3RetentionCopyRole] = [
                "session-v1.json": .legacySession, "session-v1.backup.json": .legacySession,
                "configuration-v1.json": .configuration, "configuration-v1.backup.json": .configuration,
                "onboarding-v1.json": .onboarding, "onboarding-v1.backup.json": .onboarding]
            if let role = legacy[name] { return Match(role: role) }
            if name == "selected-day-plans-v1" { return Match(role: .directory, directory: .plans) }
            if name == "selected-day-reminder-occurrences-v1" { return Match(role: .directory, directory: .reminders) }
            guard directory == .root else { return Match(role: .unknown) }
            if name == ".gentle-loop-root-v1" { return Match(role: .directory, directory: .rootProtocol) }
            if let role = storeRole(name) { return Match(role: role) }
            for suffix in ["-journal", "-wal", "-shm"] where name.hasSuffix(suffix) {
                let base = String(name.dropLast(suffix.count))
                if storeRole(base) != nil { return Match(role: .sqliteCompanion, storeBase: base) }
            }
            if name == "legacy-json-backups" { return Match(role: .directory, directory: .generations) }
            let ordinary: [String: M3RetentionCopyRole] = [
                "entitlement-v1.json": .entitlement, "entitlement-v1.backup.json": .entitlement,
                "diagnostics-v1.json": .diagnostics, "gentle-loop-v1-authority.json": .authorityMarker,
                "gentle-loop-v1-failed-adoption.json": .failedAdoptionMarker,
                ".gentle-loop-v1.lock": .lock, ".selected-day-plans-v1.lock": .lock,
                "reset-in-progress-v1.json": .resetMarker, ".selected-day-plans-v1.reset-stage": .resetStage,
                "history-recovery-manifest-v1.json": .retentionManifest,
                "history-sanitized-backup-v1.json": .retentionBackup,
                M3RetentionCopyRegistry.filename: .copyCatalog,
                "history-tracking-context-v1.json": .fixtureArtifact,
                ".history-example-owner": .fixtureArtifact, "session-v1.corrupt-example.json": .fixtureArtifact]
            return Match(role: ordinary[name] ?? .unknown)
        case .generations:
            return validGeneration(name) ? Match(role: .directory, directory: .legacy) : Match(role: .unknown)
        case .plans:
            if name == "proposals-v1" { return Match(role: .directory, directory: .proposals) }
            for suffix in [".backup.json", ".json"] {
                if let date = dated(name, prefix: "selected-day-", suffix: suffix) { return Match(role: .plan, date: date) }
            }
        case .proposals:
            if uuidName(name, prefix: "proposal-", suffix: ".json", lowercase: true) {
                return Match(role: .proposal, proposalID: UUID(uuidString: String(name.dropFirst(9).dropLast(5))))
            }
        case .reminders:
            if let date = dated(name, prefix: "reminder-occurrences-", suffix: ".json") {
                return Match(role: .reminderLedger, date: date)
            }
        case .rootProtocol:
            if ["owner.lock", "calls.lock", "attachments.lock", "state.json", "state.transition", "state.staged"].contains(name) {
                return Match(role: .rootCoordination)
            }
        }
        return Match(role: .unknown)
    }

    private static func storeRole(_ name: String) -> M3RetentionCopyRole? {
        if name == "gentle-loop-v1.sqlite" { return .authorityStore }
        for (prefix, role) in [("gentle-loop-v1.migration-", M3RetentionCopyRole.legacyImportCandidate),
                               ("gentle-loop-v1.sqlite.pre-v2-", .schemaUpgradeCopy),
                               ("gentle-loop-v1.failed-adoption-", .failedAdoptionStore)] {
            if uuidName(name, prefix: prefix, suffix: ".sqlite") { return role }
        }
        return nil
    }

    private static func uuidName(_ name: String, prefix: String, suffix: String, lowercase: Bool = false) -> Bool {
        guard name.hasPrefix(prefix), name.hasSuffix(suffix), name.count == prefix.count + 36 + suffix.count else { return false }
        let text = String(name.dropFirst(prefix.count).dropLast(suffix.count))
        guard let uuid = UUID(uuidString: text) else { return false }
        return text == (lowercase ? uuid.uuidString.lowercased() : uuid.uuidString)
    }

    private static func dated(_ name: String, prefix: String, suffix: String) -> String? {
        guard name.hasPrefix(prefix), name.hasSuffix(suffix), name.count == prefix.count + 10 + suffix.count else { return nil }
        let date = String(name.dropFirst(prefix.count).dropLast(suffix.count))
        return M3RetentionPayloadInspection.validDate(date) ? date : nil
    }

    static func validGeneration(_ name: String) -> Bool {
        // ISO8601DateFormatter's UTC internet timestamp, with colons replaced by
        // dashes, followed by UUID.uuidString. Round-trip forbids normalized dates.
        guard name.count == 57, uuidName(name, prefix: String(name.prefix(21)), suffix: ""),
              name[name.index(name.startIndex, offsetBy: 20)] == "-" else { return false }
        let timestamp = String(name.prefix(20))
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss'Z'"; formatter.isLenient = false
        guard let date = formatter.date(from: timestamp) else { return false }
        return formatter.string(from: date) == timestamp
    }
}
