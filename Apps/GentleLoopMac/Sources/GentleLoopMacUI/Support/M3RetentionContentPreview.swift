import Foundation

/// Content evidence for a past cooperating observation. Deliberately not
/// Codable: these values can contain history, and are not a permission receipt.
struct M3RetentionContentPreview: Equatable, Sendable {
    enum Blocker: Equatable, Sendable { case observedIssues, unsupportedTransformation, unsupportedContent }
    enum Disposition: Equatable, Sendable {
        case session(M3RetentionSessionCopyPlanner.Plan)
        case preserved
        case blocked(Blocker)
    }
    struct Entry: Equatable, Sendable {
        let observation: M3RetentionCopyEntry
        let disposition: Disposition
    }
    let authority: M3RetentionAuthoritySample
    let cutoff: Date
    let entries: [Entry]

    /// Invoked only after admission has returned and its leases have unwound.
    static func compose(_ capture: M3RetentionSessionSourceCapture, cutoff: Date) throws -> Self {
        guard cutoff.timeIntervalSinceReferenceDate.isFinite else { throw M3RetentionPreviewError.invalidCutoff }
        let sample = capture.authority.copies.inventory
        guard sample.issues.isEmpty else { throw M3RetentionInventoryError.staleSample }
        var entries: [Entry] = []
        for entry in sample.entries {
            let disposition: Disposition
            if entry.role == .legacySession, let source = capture.sources[entry.relativePath] {
                guard sample.entries.filter({ $0.relativePath == entry.relativePath }) == [entry],
                      Int64(source.count) == entry.metadata?.size,
                      M3HistoryFiles.digest(source) == entry.digest else { throw M3RetentionPreviewError.sourceMismatch }
                let observation = M3RetentionSessionCopyPlanner.Observation(sample: sample, entry: entry)
                let plan = M3RetentionSessionCopyPlanner.plan(observation: observation, source: source, cutoff: cutoff)
                switch plan.disposition {
                case .candidate, .unchanged:
                    try M3RetentionSessionCopyPlanner.verify(plan, observation: observation, source: source, cutoff: cutoff)
                case .blocked: break
                }
                disposition = .session(plan)
            } else if !entry.issues.isEmpty {
                disposition = .blocked(.observedIssues)
            } else {
                switch entry.role {
                case .proposal, .reminderLedger: disposition = .blocked(.unsupportedTransformation)
                case .configuration, .onboarding, .plan, .entitlement, .diagnostics, .authorityMarker:
                    disposition = entry.payload == .supportedPreservedData ? .preserved : .blocked(.unsupportedContent)
                case .directory, .lock:
                    disposition = entry.role == .directory || entry.payload == .coordination
                        ? .preserved : .blocked(.unsupportedContent)
                default: disposition = .blocked(.unsupportedTransformation)
                }
            }
            entries.append(.init(observation: entry, disposition: disposition))
        }
        return .init(authority: capture.authority, cutoff: cutoff, entries: entries)
    }
}

/// Only immutable values cross the repository context boundary, never a lease,
/// descriptor, repository callback, or authority to write the candidate.
struct M3RetentionSessionSourceCapture: Sendable {
    let authority: M3RetentionAuthoritySample
    let sources: [String: Data]
}

enum M3RetentionPreviewError: Error, Equatable {
    enum Resource: Equatable { case fileBytes, retainedBytes, readBytes, entries }
    case invalidCutoff, invalidLimits, incompleteInventory, sourceMismatch
    case budgetExceeded(Resource)
}

/// Internal support limits, not a product cutoff or ownership policy. There is
/// no wall-clock guarantee: context admission, I/O and codecs are synchronous.
struct M3RetentionPreviewLimits: Sendable {
    var fileBytes = M3RetentionPayloadInspection.maximumBytes
    var retainedBytes = 32 * 1_024 * 1_024
    var readBytes = 64 * 1_024 * 1_024
    var entries = 4_096
}

/// Confined to one synchronous capture. Both observations share this budget.
/// Each non-dot listed name and each visited child costs one entry; neither the
/// root metadata read nor the synthetic authority-pair issue is a child.
final class M3RetentionPreviewBudget {
    let limits: M3RetentionPreviewLimits
    private var listedAndVisited = 0
    private var reservedReadBytes = 0
    private var retainedBytes = 0

    init(_ limits: M3RetentionPreviewLimits) throws {
        let maximum = M3RetentionPreviewLimits()
        guard limits.fileBytes >= 0, limits.fileBytes <= M3RetentionPayloadInspection.maximumBytes,
              limits.retainedBytes >= 0, limits.retainedBytes <= maximum.retainedBytes,
              limits.readBytes >= 0, limits.readBytes <= maximum.readBytes,
              limits.entries >= 0, limits.entries <= maximum.entries else {
            throw M3RetentionPreviewError.invalidLimits
        }
        self.limits = limits
    }
    func entry() throws {
        guard listedAndVisited < limits.entries else { throw M3RetentionPreviewError.budgetExceeded(.entries) }
        listedAndVisited += 1
    }
    func reserveRead(_ size: Int64) throws {
        guard size >= 0, size <= limits.fileBytes else { throw M3RetentionPreviewError.budgetExceeded(.fileBytes) }
        let count = Int(size)
        guard count <= limits.readBytes - reservedReadBytes else { throw M3RetentionPreviewError.budgetExceeded(.readBytes) }
        reservedReadBytes += count
    }
    func retain(_ count: Int) throws {
        guard count <= limits.retainedBytes - retainedBytes else { throw M3RetentionPreviewError.budgetExceeded(.retainedBytes) }
        retainedBytes += count
    }
}

/// Only the descriptor reader and synthetic tests implement this bounded seam.
/// Enumeration charges while collecting, and content reads never exceed their
/// reserved expected length. It cannot be replaced by an unbounded URL reader.
protocol M3RetentionSessionSourceReading: M3RetentionInventoryReading {
    func children(_ path: [String], budget: M3RetentionPreviewBudget) throws -> [String]
    func contents(_ path: [String], expectedSize: Int) throws -> Data
}
