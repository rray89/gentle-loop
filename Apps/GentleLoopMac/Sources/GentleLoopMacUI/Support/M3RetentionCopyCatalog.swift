import Foundation
import GentleLoopCore

/// Closed operation policy. Observational roles/proofs remain unchanged: this
/// policy is consumed only by the existing admitted confirmed-clear executor.
enum M3RetentionCopyCatalog {
    static let contentRoles: [M3RetentionCopyRole] = [
        .legacySession, .configuration, .onboarding, .plan, .proposal, .reminderLedger,
        .entitlement, .diagnostics, .retentionBackup, .retentionManifest, .copyCatalog, .rootCoordination
    ]
    private struct PlanEnvelope: Codable { let schemaVersion: Int; let plan: SelectedDayPlan }

    static func validatePreservedCopies(_ capture: M3RetentionSessionSourceCapture,
                                        excluding removed: Set<String> = []) throws {
        try validatePreservedCopies(capture.authority.copies.inventory.entries.filter {
            !removed.contains($0.relativePath)
        }, capture: capture)
    }

    private static func validatePreservedCopies(_ entries: [M3RetentionCopyEntry],
                                                capture: M3RetentionSessionSourceCapture) throws {
        var plans: [String: [String: SelectedDayPlan]] = [:]
        for entry in entries where entry.role == .plan {
            let source = try bytes(entry, capture)
            let value = try M3RetentionPayloadInspection.strictDecode(PlanEnvelope.self, from: source)
            guard value.schemaVersion == FileSelectedDayPlanStore.currentSchemaVersion else {
                throw M3HistoryRetentionError.unsafeEvidence
            }
            // The real file codec already validated the filename/date and plan.
            // Preserve primary/backup independently; a reminder must name one
            // unambiguous same-scope plan revision, never a different generation.
            let scope = try copyScope(entry.relativePath)
            let key = value.plan.date.storageKey + ":" + String(value.plan.revision)
            if let existing = plans[scope]?[key], existing != value.plan { throw M3HistoryRetentionError.unsafeEvidence }
            plans[scope, default: [:]][key] = value.plan
        }
        for entry in entries {
            switch entry.role {
            case .configuration:
                let value = try M3RetentionPayloadInspection.strictDecode(GentleLoopConfiguration.self, from: bytes(entry, capture))
                guard value.schemaVersion == GentleLoopConfiguration.currentSchemaVersion else { throw M3HistoryRetentionError.unsafeEvidence }
                try value.validate()
            case .onboarding:
                let value = try M3RetentionPayloadInspection.strictDecode(OnboardingProgress.self, from: bytes(entry, capture))
                guard value.schemaVersion == OnboardingProgress.currentSchemaVersion else { throw M3HistoryRetentionError.unsafeEvidence }
                try value.validate()
            case .entitlement:
                let value = try M3RetentionPayloadInspection.strictDecode(EntitlementLedger.self, from: bytes(entry, capture))
                guard value.schemaVersion == EntitlementLedger.currentSchemaVersion else { throw M3HistoryRetentionError.unsafeEvidence }
                try EntitlementLedgerValidator.validate(value)
            case .diagnostics:
                _ = try M3RetentionPayloadInspection.strictDecode([LocalDiagnosticEntry].self, from: bytes(entry, capture))
            case .proposal:
                let name = (entry.relativePath as NSString).lastPathComponent
                guard name.hasPrefix("proposal-"), name.hasSuffix(".json"),
                      let id = UUID(uuidString: String(name.dropFirst(9).dropLast(5))) else { throw M3HistoryRetentionError.unsafeEvidence }
                try M3RetentionSupportedAuthority.validateProposal(bytes(entry, capture), id: id)
            case .reminderLedger:
                let value = try M3RetentionPayloadInspection.strictDecode(
                    FileSelectedDayPlanReminderOccurrenceStore.Document.self, from: bytes(entry, capture))
                guard value.schemaVersion == 1 else { throw M3HistoryRetentionError.unsafeEvidence }
                let scope = try copyScope(entry.relativePath)
                for occurrence in value.occurrences {
                    let key = occurrence.date.storageKey + ":" + String(occurrence.planRevision)
                    guard let plan = plans[scope]?[key] else { throw M3HistoryRetentionError.unsafeEvidence }
                    try M3RetentionSupportedAuthority.validateReminders([occurrence], plan: plan)
                }
            default: break
            }
        }
    }

    private static func bytes(_ entry: M3RetentionCopyEntry, _ capture: M3RetentionSessionSourceCapture) throws -> Data {
        guard entry.issues.isEmpty, let source = capture.sources[entry.relativePath],
              Int64(source.count) == entry.metadata?.size,
              M3HistoryFiles.digest(source) == entry.digest else { throw M3HistoryRetentionError.unsafeEvidence }
        return source
    }

    private static func copyScope(_ path: String) throws -> String {
        let parts = path.split(separator: "/").map(String.init)
        if parts.first == "legacy-json-backups" {
            guard parts.count >= 4 else { throw M3HistoryRetentionError.unsafeEvidence }
            return parts.prefix(2).joined(separator: "/")
        }
        return "root"
    }
}

extension M3RetentionCopyCatalog {
    /// The creation registry is immutable during a clear. Its exact bytes are
    /// also a preserved journal entry; this metadata only selects each already
    /// retired unit's action. Root admission remains a separate requirement.
    struct FrozenRegistry: Codable, Equatable, Sendable {
        enum Action: String, Codable, Sendable { case process, remove }
        struct Unit: Codable, Equatable, Sendable {
            let id: UUID
            let registryUnitDigest: String
            let producer: M3RetentionCopyRegistry.Producer
            let path: String
            let members: [String]
            let action: Action
            let reason: String
        }
        let version: Int
        let catalogID: UUID
        let registryDigest: String
        let units: [Unit]

        var removedPaths: Set<String> {
            Set(units.filter { $0.action == .remove }.flatMap(\.members))
        }
        var requiresAttachmentDrain: Bool { units.contains { $0.producer.isStore } }

        func validate(entries: [M3HistoryCopyJournal.Entry]) throws {
            guard version == 1, M3HistoryCopyJournal.digest(registryDigest),
                  units.count <= 1_024, Set(units.map(\.id)).count == units.count,
                  Set(units.map(\.path)).count == units.count,
                  entries.first(where: { $0.path == M3RetentionCopyRegistry.filename })?.sourceDigest == registryDigest else {
                throw M3HistoryRetentionError.invalidManifest
            }
            var allMembers = Set<String>()
            for unit in units {
                guard M3HistoryCopyJournal.digest(unit.registryUnitDigest),
                      Set(unit.members).count == unit.members.count,
                      unit.members == unit.members.sorted(), !unit.reason.isEmpty else {
                    throw M3HistoryRetentionError.invalidManifest
                }
                for path in unit.members {
                    guard allMembers.insert(path).inserted,
                          let entry = entries.first(where: { $0.path == path }), entry.copyID == unit.id,
                          (unit.action == .remove) == (entry.action == .remove),
                          unit.action != .remove || entry.reason == unit.reason else {
                        throw M3HistoryRetentionError.invalidManifest
                    }
                }
            }
            guard entries.filter({ $0.copyID != nil }).allSatisfy({ allMembers.contains($0.path) }) else {
                throw M3HistoryRetentionError.invalidManifest
            }
        }
    }

        static func freezeRegistry(_ registry: M3RetentionCopyRegistry,
                               capture: M3RetentionSessionSourceCapture, cutoff: Date,
                               prior: M3HistoryCopyJournal?) throws -> FrozenRegistry {
        try registry.validate()
        let sample = capture.authority.copies.inventory
        guard let registryEntry = sample.entries.first(where: { $0.relativePath == M3RetentionCopyRegistry.filename }),
              let registryBytes = capture.sources[M3RetentionCopyRegistry.filename],
              registryEntry.digest == M3HistoryFiles.digest(registryBytes),
              registryBytes == (try M3HistoryFiles.encode(registry)) else { throw M3HistoryRetentionError.unsafeEvidence }
        let observed = Dictionary(uniqueKeysWithValues: sample.entries.map { ($0.relativePath, $0) })
        if let earlier = prior?.catalog {
            guard earlier.catalogID == registry.catalogID else { throw M3HistoryRetentionError.unsafeEvidence }
            // Real ready producers may append units. Every previously frozen
            // unit must remain byte-for-byte the same typed producer receipt;
            // a whole-registry hash cannot distinguish append from alteration.
            for previous in earlier.units {
                guard let current = registry.units.first(where: { $0.id == previous.id }),
                      try M3HistoryFiles.digest(M3HistoryFiles.encode(current)) == previous.registryUnitDigest else {
                    throw M3HistoryRetentionError.unsafeEvidence
                }
            }
        }
        var units: [FrozenRegistry.Unit] = []
        var registered = Set<String>()
        for unit in registry.units {
            guard unit.state == .retired else { throw M3HistoryRetentionError.unsafeEvidence }
            let expected = Set(unit.members.map(\.path))
            let present = sample.entries.filter {
                $0.relativePath == unit.path || $0.relativePath.hasPrefix(unit.path + "/")
                    || (unit.producer.isStore && $0.relativePath.hasPrefix(unit.path + "-"))
            }
            guard Set(present.map(\.relativePath)).isSubset(of: expected) else { throw M3HistoryRetentionError.unsafeEvidence }
            for member in unit.members {
                guard registered.insert(member.path).inserted else { throw M3HistoryRetentionError.unsafeEvidence }
                let previous = prior?.entries.first { $0.path == member.path && $0.copyID == unit.id }
                guard let current = observed[member.path], let metadata = current.metadata else {
                    guard previous?.action == .remove else { throw M3HistoryRetentionError.unsafeEvidence }
                    continue
                }
                guard metadata.kind == member.kind, metadata.device == sample.root.device,
                      metadata.kind == .directory || metadata.links == 1,
                      metadata.kind == .directory || (current.digest != nil && metadata.size >= 0
                          && metadata.size <= M3RetentionPayloadInspection.maximumBytes),
                      current.issues.allSatisfy({ [.unsupportedPayload, .payloadNotInspected,
                          .competingSchemaMigration, .sqliteCompanion, .wrongEnvironment].contains($0) }) else {
                    throw M3HistoryRetentionError.unsafeEvidence
                }
                if unit.producer.isStore {
                    guard current.digest == unit.closedStoreDigests?[member.path] else {
                        throw M3HistoryRetentionError.unsafeEvidence
                    }
                }
                if metadata.kind == .directory {
                    guard metadata.inode == member.metadata.inode else { throw M3HistoryRetentionError.unsafeEvidence }
                } else if metadata != member.metadata {
                    guard previous?.action == .session,
                          current.digest == previous?.resultDigest else { throw M3HistoryRetentionError.unsafeEvidence }
                }
            }
            // Absence remains an explicit disposition in every later journal.
            // Dropping this unit would discard the only immutable proof that
            // distinguishes an earlier acknowledged removal from missing data.
            if present.isEmpty {
                guard prior?.catalog?.catalogID == registry.catalogID,
                      let removed = prior?.catalog?.units.first(where: { $0.id == unit.id }),
                      removed.action == .remove, removed.producer == unit.producer, removed.path == unit.path,
                      removed.members == unit.members.map(\.path).sorted(),
                      unit.members.allSatisfy({ member in
                          prior?.entries.contains(where: { $0.path == member.path && $0.copyID == unit.id
                              && $0.action == .remove && $0.metadata == member.metadata }) == true
                      }) else { throw M3HistoryRetentionError.unsafeEvidence }
                units.append(removed)
                continue
            }
            guard present.count == unit.members.count else { throw M3HistoryRetentionError.unsafeEvidence }
            let action: FrozenRegistry.Action
            let reason: String
            switch unit.producer {
            case .ownedExampleSession:
                action = .remove; reason = "owned-retired-corrupt-session"
            case .ownedExampleStore, .managedStore:
                action = .remove; reason = "owned-retired-closed-store"
            case .legacyBootstrap:
                // This catch covers only bounded in-memory content decisions
                // after provenance and full member identity checks above. I/O,
                // unknown paths and incomplete inventory cannot reach it.
                do {
                    try validatePreservedCopies(present, capture: capture)
                    for entry in present where entry.role == .legacySession {
                        let source = try bytes(entry, capture)
                        let observation = M3RetentionSessionCopyPlanner.Observation(sample: sample, entry: entry)
                        let plan = M3RetentionSessionCopyPlanner.plan(observation: observation, source: source, cutoff: cutoff)
                        _ = try M3RetentionSessionCopyPlanner.verify(plan, observation: observation, source: source, cutoff: cutoff)
                    }
                    action = .process; reason = "owned-retired-supported-generation"
                } catch {
                    action = .remove; reason = "owned-retired-unsupported-content"
                }
            }
            units.append(.init(id: unit.id, registryUnitDigest: try M3HistoryFiles.digest(M3HistoryFiles.encode(unit)),
                               producer: unit.producer, path: unit.path,
                               members: present.map(\.relativePath).sorted(), action: action, reason: reason))
        }
        // Every historical generation and closed-store-shaped member must be
        // accounted for by a real producer. Recognizing its name is insufficient.
        guard sample.entries.filter({
            ($0.relativePath.hasPrefix("legacy-json-backups/") && $0.role != .retentionStage)
                || [.schemaUpgradeCopy, .failedAdoptionStore, .sqliteCompanion].contains($0.role)
                || $0.relativePath == "session-v1.corrupt-example.json"
        }).allSatisfy({ registered.contains($0.relativePath) }) else { throw M3HistoryRetentionError.unsafeEvidence }
        return .init(version: 1, catalogID: registry.catalogID,
                     registryDigest: M3HistoryFiles.digest(registryBytes), units: units.sorted { $0.path < $1.path })
    }
    }
