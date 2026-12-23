import Foundation

/// Versioned execution metadata only. Source/candidate interval bytes never
/// enter this receipt. V2 retains its owned Stage1 contract; V3 additionally
/// requires the managed root binding and finite producer catalog. The manifest
/// seal alone is neither production ownership nor a generic delete plan.
struct M3HistoryCopyJournal: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable { case preserve, directory, session, remove, authority }
    struct Entry: Codable, Equatable, Sendable {
        let path: String
        let role: M3RetentionCopyRole
        let metadata: M3RetentionFileMetadata
        let action: Action
        let sourceDigest: String?
        let resultDigest: String?
        let schema: Int?
        let removed: [Int]
        let retained: [Int]
        let reason: String
        var copyID: UUID? = nil
    }
    let root: M3RetentionFileMetadata
    let context: M3HistoryTrackingContext
    let authoritySourceDigest: String
    var authorityResultDigest: String?
    let priorBackupDigest: String?
    var backupResultDigest: String?
    let entries: [Entry]
    var content: M3RetentionSupportedAuthority.Evidence? = nil
    var staging: M3HistoryStaging? = nil
    var catalog: M3RetentionCopyCatalog.FrozenRegistry? = nil

    func validate() throws {
        guard root.kind == .directory, context.version == 1, context.configurationRevision >= 0,
              TimeZone.knownTimeZoneIdentifiers.contains(context.anchorTimeZoneIdentifier),
              Self.digest(context.configurationDigest),
              Self.digest(authoritySourceDigest), authorityResultDigest.map(Self.digest) ?? true,
              priorBackupDigest.map(Self.digest) ?? true, backupResultDigest.map(Self.digest) ?? true,
              (authorityResultDigest == nil) == (backupResultDigest == nil),
              entries.count <= 4_096, Set(entries.map(\.path)).count == entries.count,
              entries.filter({ $0.action == .authority }).count == 1 else { throw M3HistoryRetentionError.invalidManifest }
        if let content {
            guard content.version == 1, content.snapshotDigest == authoritySourceDigest,
                  content.quarantineCount == content.quarantineDigests.count,
                  content.quarantineAction == "remove-owned-quarantined-history",
                  content.quarantineDigests.allSatisfy(Self.digest) else { throw M3HistoryRetentionError.invalidManifest }
        }
        if let staging {
            try staging.validate(operationID: staging.operationID,
                targets: entries.filter { $0.action == .session }.map(\.path))
        }
        try catalog?.validate(entries: entries)
        for entry in entries {
            guard !entry.path.isEmpty, !entry.path.hasPrefix("/"),
                  entry.path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                      !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0")
                  }), ![M3HistoryRetention.manifestFilename, M3HistoryRetention.backupFilename].contains(entry.path),
                  entry.metadata.device == root.device,
                  entry.sourceDigest.map(Self.digest) ?? (entry.metadata.kind == .directory),
                  entry.resultDigest.map(Self.digest) ?? (entry.action != .session),
                  !entry.reason.isEmpty else { throw M3HistoryRetentionError.invalidManifest }
            if entry.action == .session {
                guard entry.role == .legacySession, entry.schema == 6,
                      entry.removed.count == 4, entry.retained.count == 4,
                      (entry.removed + entry.retained).allSatisfy({ $0 >= 0 && $0 <= 1_000_000 }),
                      (entry.removed.reduce(0, +) == 0) == (entry.sourceDigest == entry.resultDigest) else {
                    throw M3HistoryRetentionError.invalidManifest
                }
            }
        }
    }

    static func digest(_ value: String) -> Bool { value.count == 64 && value.allSatisfy(\.isHexDigit) }
    static func snapshotDigest(_ snapshot: M3DataSnapshot) throws -> String {
        try M3HistoryFiles.digest(M3HistoryFiles.encode(snapshot))
    }
}

extension M3HistoryCopyJournal {
    static func freeze(_ capture: M3RetentionSessionSourceCapture, context: M3HistoryTrackingContext,
                       cutoff: Date, priorBackupDigest: String?, supportedContent: Bool = false,
                       operationID: UUID? = nil, registry: M3RetentionCopyRegistry? = nil,
                       prior: M3HistoryCopyJournal? = nil, coordination: [String: Data] = [:]) throws -> Self {
        let sample = capture.authority.copies.inventory
        guard sample.issues.isEmpty else { throw M3HistoryRetentionError.unsafeEvidence }
        try validateCoordination(sample, sources: capture.sources, coordination: coordination)
        let content = try supportedContent
            ? M3RetentionSupportedAuthority.inspect(capture.authority.snapshot, cutoff: cutoff, phase: .beforeClear) : nil
        let catalog = try registry.map {
            try M3RetentionCopyCatalog.freezeRegistry($0, capture: capture, cutoff: cutoff, prior: prior)
        }
        if supportedContent {
            try M3RetentionCopyCatalog.validatePreservedCopies(capture, excluding: catalog?.removedPaths ?? [])
        }
        var entries = try sample.entries.compactMap { entry -> Entry? in
            if [M3HistoryRetention.manifestFilename, M3HistoryRetention.backupFilename].contains(entry.relativePath) { return nil }
            if coordination[entry.relativePath] != nil { return nil }
            guard let metadata = entry.metadata, metadata.device == sample.root.device,
                  metadata.kind == .directory || (metadata.kind == .regular && metadata.links == 1),
                  metadata.size >= 0 else { throw M3HistoryRetentionError.unsafeEvidence }
            var action = Action.preserve, result = entry.digest, schema: Int?
            var removed: [Int] = [], retained: [Int] = [], reason = "preserved-supported-role"
            let unit = catalog?.units.first { $0.members.contains(entry.relativePath) }
            if let unit, unit.action == .remove {
                return Entry(path: entry.relativePath, role: entry.role, metadata: metadata, action: .remove,
                    sourceDigest: entry.digest, resultDigest: nil, schema: nil,
                    removed: [], retained: [], reason: unit.reason, copyID: unit.id)
            }
            switch entry.role {
            case .directory:
                guard entry.issues.isEmpty else { throw M3HistoryRetentionError.unsafeEvidence }
                action = .directory; reason = "preserved-container"
            case .authorityStore:
                guard entry.relativePath == M3DataBootstrap.storeFilename,
                      entry.issues == [.payloadNotInspected] else { throw M3HistoryRetentionError.unsafeEvidence }
                action = .authority; reason = "owned-typed-authority"
            case .legacySession:
                guard let source = capture.sources[entry.relativePath] else { throw M3HistoryRetentionError.unsafeEvidence }
                let observation = M3RetentionSessionCopyPlanner.Observation(sample: sample, entry: entry)
                let plan = M3RetentionSessionCopyPlanner.plan(observation: observation, source: source, cutoff: cutoff)
                let evidence = try M3RetentionSessionCopyPlanner.verify(plan, observation: observation, source: source, cutoff: cutoff)
                action = .session; result = evidence.resultDigest; schema = 6
                removed = counts(evidence.removed); retained = counts(evidence.retained); reason = "verified-schema6-session"
            case .configuration, .onboarding, .plan, .entitlement, .diagnostics, .authorityMarker:
                guard entry.issues.isEmpty, entry.payload == .supportedPreservedData else { throw M3HistoryRetentionError.unsafeEvidence }
            case .proposal, .reminderLedger:
                guard supportedContent, entry.issues.isEmpty, entry.payload == .supportedHistoryAndRuntime else {
                    throw M3HistoryRetentionError.unsafeEvidence
                }
                reason = entry.role == .proposal ? "supported-authored-proposal" : "supported-normalized-reminder"
            case .lock:
                guard entry.issues.isEmpty, entry.payload == .coordination else { throw M3HistoryRetentionError.unsafeEvidence }
            case .copyCatalog:
                guard let catalog, entry.relativePath == M3RetentionCopyRegistry.filename,
                      entry.digest == catalog.registryDigest,
                      entry.issues == [.retentionEvidenceUnresolved, .payloadNotInspected] else {
                    throw M3HistoryRetentionError.unsafeEvidence
                }
                reason = "preserved-bound-producer-catalog"
            case .fixtureArtifact:
                guard [".history-example-owner", M3HistoryRetention.contextFilename, "session-v1.corrupt-example.json"].contains(entry.relativePath),
                      entry.issues.allSatisfy({ $0 == .wrongEnvironment || $0 == .payloadNotInspected }) else {
                    throw M3HistoryRetentionError.unsafeEvidence
                }
                if entry.relativePath == "session-v1.corrupt-example.json" {
                    guard catalog == nil else { throw M3HistoryRetentionError.unsafeEvidence }
                    action = .remove; result = nil; reason = "explicit-owned-retired-corrupt-example"
                } else { reason = "owned-example-coordination" }
            default: throw M3HistoryRetentionError.unsafeEvidence
            }
            return Entry(path: entry.relativePath, role: entry.role, metadata: metadata, action: action,
                         sourceDigest: entry.digest, resultDigest: result, schema: schema,
                         removed: removed, retained: retained, reason: reason, copyID: unit?.id)
        }
        if let catalog {
            let present = Set(sample.entries.map(\.relativePath))
            for unit in catalog.units where unit.action == .remove {
                for path in unit.members where !present.contains(path) {
                    guard let entry = prior?.entries.first(where: {
                        $0.path == path && $0.copyID == unit.id && $0.action == .remove
                    }) else { throw M3HistoryRetentionError.unsafeEvidence }
                    entries.append(entry)
                }
            }
            entries.sort { $0.path < $1.path }
        }
        var value = Self(root: sample.root, context: context,
                         authoritySourceDigest: try snapshotDigest(capture.authority.snapshot),
                         authorityResultDigest: nil, priorBackupDigest: priorBackupDigest,
                         backupResultDigest: nil, entries: entries)
        value.content = content
        value.catalog = catalog
        if supportedContent {
            guard let operationID else { throw M3HistoryRetentionError.invalidManifest }
            value.staging = .init(operationID: operationID, targets: entries.filter { $0.action == .session }.map(\.path))
        }
        try value.validate()
        return value
    }

    /// Rechecks the entire frozen tree, including preserved files and missing,
    /// replaced or added entries. Only listed remove/result states can differ.
    func check(_ sample: M3RetentionCopySample, sources: [String: Data], snapshot: M3DataSnapshot?,
               cutoff: Date, completed: Bool, hasManifest: Bool = true,
               coordination: [String: Data] = [:]) throws {
        try validate()
        try Self.validateCoordination(sample, sources: sources, coordination: coordination)
        guard sample.issues.isEmpty, sample.root.device == root.device, sample.root.inode == root.inode else {
            throw M3HistoryRetentionError.unsafeEvidence
        }
        if let snapshot {
            let digest = try Self.snapshotDigest(snapshot)
            guard digest == authoritySourceDigest || digest == authorityResultDigest,
                  !completed || digest == authorityResultDigest else { throw M3HistoryRetentionError.stalePreview }
            if content != nil {
                _ = try M3RetentionSupportedAuthority.inspect(snapshot, cutoff: cutoff,
                    phase: digest == authorityResultDigest ? .completed : .beforeClear)
            }
        }
        let current = Dictionary(uniqueKeysWithValues: sample.entries.map { ($0.relativePath, $0) })
        let slots = staging?.paths ?? []
        let allowed = Set(entries.map(\.path)).union([M3HistoryRetention.manifestFilename, M3HistoryRetention.backupFilename])
            .union(slots).union(coordination.keys)
        guard Set(current.keys).isSubset(of: allowed),
              !hasManifest || current[M3HistoryRetention.manifestFilename] != nil else { throw M3HistoryRetentionError.unsafeEvidence }
        for path in slots {
            guard let slot = current[path] else { continue }
            guard !completed, slot.role == .retentionStage, let metadata = slot.metadata,
                  metadata.kind == .regular, metadata.links == 1, metadata.device == root.device,
                  metadata.size >= 0, metadata.size <= M3RetentionPayloadInspection.maximumBytes,
                  slot.digest != nil, slot.issues == [.retentionEvidenceUnresolved, .payloadNotInspected] else {
                throw M3HistoryRetentionError.unsafeEvidence
            }
        }
        if let backup = current[M3HistoryRetention.backupFilename] {
            guard let digest = backup.digest, digest == priorBackupDigest || digest == backupResultDigest,
                  !completed || digest == backupResultDigest else { throw M3HistoryRetentionError.verificationFailed }
        } else if completed || priorBackupDigest != nil { throw M3HistoryRetentionError.verificationFailed }
        for entry in entries {
            guard let now = current[entry.path] else {
                guard entry.action == .remove, hasManifest else { throw M3HistoryRetentionError.unsafeEvidence }
                continue
            }
            guard now.role == entry.role, let metadata = now.metadata,
                  metadata.kind == entry.metadata.kind, metadata.device == root.device,
                  metadata.kind == .directory || metadata.links == 1 else { throw M3HistoryRetentionError.unsafeEvidence }
            if entry.action == .directory || entry.action == .authority
                || (entry.action == .remove && metadata.kind == .directory) {
                guard metadata.inode == entry.metadata.inode else { throw M3HistoryRetentionError.unsafeEvidence }
                if completed && entry.action == .remove { throw M3HistoryRetentionError.verificationFailed }
            } else if entry.action == .session, now.digest == entry.resultDigest,
                      entry.resultDigest != entry.sourceDigest {
                guard let source = sources[entry.path] else { throw M3HistoryRetentionError.verificationFailed }
                let observation = M3RetentionSessionCopyPlanner.Observation(sample: sample, entry: now)
                let plan = M3RetentionSessionCopyPlanner.plan(observation: observation, source: source, cutoff: cutoff)
                let evidence = try M3RetentionSessionCopyPlanner.verify(plan, observation: observation, source: source, cutoff: cutoff)
                guard evidence.removed.total == 0, Self.counts(evidence.retained) == entry.retained else {
                    throw M3HistoryRetentionError.verificationFailed
                }
            } else {
                guard now.digest == entry.sourceDigest, metadata == entry.metadata else {
                    throw M3HistoryRetentionError.unsafeEvidence
                }
                if completed && (entry.action == .remove || (entry.action == .session && entry.resultDigest != entry.sourceDigest)) {
                    throw M3HistoryRetentionError.verificationFailed
                }
            }
        }
    }

    static func counts(_ value: M3RetentionSessionCopyPlanner.Counts) -> [Int] {
        [value.intents, value.routines, value.schedules, value.presence]
    }

    /// The caller obtains this exact map from the live Core permit. Comparing
    /// its bytes to the bounded capture is required before coordination can be
    /// excluded from an immutable user-source digest or journal action set.
    static func validateCoordination(_ sample: M3RetentionCopySample, sources: [String: Data],
                                     coordination: [String: Data]) throws {
        let observed = sample.entries.filter { $0.role == .rootCoordination }
        guard Set(observed.map(\.relativePath)) == Set(coordination.keys) else { throw M3HistoryRetentionError.unsafeEvidence }
        for entry in observed {
            guard let bytes = coordination[entry.relativePath], sources[entry.relativePath] == bytes,
                  entry.digest == M3HistoryFiles.digest(bytes), entry.metadata?.size == Int64(bytes.count),
                  entry.metadata?.kind == .regular, entry.metadata?.links == 1,
                  entry.issues == [.retentionEvidenceUnresolved, .payloadNotInspected] else {
                throw M3HistoryRetentionError.unsafeEvidence
            }
        }
    }

    static func sourceObservationDigest(_ capture: M3RetentionSessionSourceCapture,
                                        staging: Set<String>, coordination: [String: Data]) throws -> String {
        struct Node: Codable {
            let path: String
            let directoryDevice: UInt64?
            let directoryInode: UInt64?
            let file: M3RetentionCopyEntry?
        }
        struct Observation: Codable {
            let version: Int
            let rootDevice: UInt64
            let rootInode: UInt64
            let nodes: [Node]
        }
        let sample = capture.authority.copies.inventory
        guard sample.issues.isEmpty else { throw M3HistoryRetentionError.unsafeEvidence }
        try validateCoordination(sample, sources: capture.sources, coordination: coordination)
        let nodes: [Node] = try sample.entries.filter {
            $0.relativePath != M3HistoryRetention.manifestFilename && !staging.contains($0.relativePath)
                && coordination[$0.relativePath] == nil
        }.map { entry in
            guard let metadata = entry.metadata else { throw M3HistoryRetentionError.unsafeEvidence }
            if metadata.kind == .directory {
                guard entry.role == .directory, entry.issues.isEmpty else { throw M3HistoryRetentionError.unsafeEvidence }
                return Node(path: entry.relativePath, directoryDevice: metadata.device, directoryInode: metadata.inode, file: nil)
            }
            return Node(path: entry.relativePath, directoryDevice: nil, directoryInode: nil, file: entry)
        }
        return try M3HistoryFiles.digest(M3HistoryFiles.encode(Observation(version: 1, rootDevice: sample.root.device,
            rootInode: sample.root.inode, nodes: nodes)))
    }
}
