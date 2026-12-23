import CryptoKit
import Foundation

/// The explicitly-confirmed proposal layer for local Agent plan changes.
/// It owns proposal construction, stable summaries, hash verification, and
/// stale rejection while delegating every plan write to `PlanCommandService`.
public struct PlanProposalService: Sendable {
    private let planService: PlanCommandService
    private let proposalStore: any PlanProposalStoring
    private let makeID: @Sendable () -> UUID
    private let authorizesDate: @Sendable (SelectedDayPlanDate) -> Bool
    private let writeGate: WriteGate?
    private let readGate: WriteGate?

    /// Runs one whole operation, or throws without running it. Adapters use a
    /// write gate to keep proposals and applies out of a calendar another
    /// owner is executing, and a read gate to serialize inspection with it.
    public typealias WriteGate = @Sendable (_ operation: () throws -> Void) throws -> Void

    public init(
        planService: PlanCommandService,
        proposalStore: any PlanProposalStoring,
        makeID: @escaping @Sendable () -> UUID = UUID.init,
        authorizedDate: SelectedDayPlanDate? = nil
    ) {
        self.init(planService: planService, proposalStore: proposalStore, makeID: makeID) {
            authorizedDate == nil || authorizedDate == $0
        }
    }

    /// Adapters with a changing date scope supply a check evaluated for each
    /// operation, including the stored proposal's date at apply time.
    public init(
        planService: PlanCommandService,
        proposalStore: any PlanProposalStoring,
        makeID: @escaping @Sendable () -> UUID = UUID.init,
        writeGate: WriteGate? = nil,
        readGate: WriteGate? = nil,
        authorizesDate: @escaping @Sendable (SelectedDayPlanDate) -> Bool
    ) {
        self.planService = planService
        self.proposalStore = proposalStore
        self.makeID = makeID
        self.writeGate = writeGate
        self.readGate = readGate
        self.authorizesDate = authorizesDate
    }

    private func gated<T>(_ gate: WriteGate?, _ operation: () throws -> T) throws -> T {
        guard let gate else { return try operation() }
        var result: Result<T, any Error>?
        try gate { result = Result { try operation() } }
        guard let result else { throw PlanProposalServiceError.invalidProposal }
        return try result.get()
    }

    public func inspect(
        date: SelectedDayPlanDate
    ) throws -> PlanProposalInspection {
        try validateAuthorizedDate(date)
        return try gated(readGate) {
            PlanProposalInspection(
                plan: try planService.load(for: date),
                workday: try planService.workday(for: date),
                supportedOperations: [.create, .edit, .move]
            )
        }
    }

    @discardableResult
    public func propose(
        _ request: PlanChangeRequest
    ) throws -> PlanProposal {
        try gated(writeGate) { try proposeUngated(request) }
    }

    private func proposeUngated(
        _ request: PlanChangeRequest
    ) throws -> PlanProposal {
        try validateAuthorizedDate(request.date)
        guard request.operation.isSupportedInM2 else {
            throw PlanProposalServiceError.unsupportedOperation(
                request.operation
            )
        }

        let current = try planService.load(for: request.date)
        let workday = try planService.workday(for: request.date)
        let proposedBlocks = try applying(request, to: current.blocks)
        do {
            try planService.validateEditableMutation(
                blocks: proposedBlocks, for: request.date
            )
        } catch PlanCommandServiceError.pastTimeReadOnly {
            throw PlanProposalServiceError.pastTimeReadOnly
        }
        let (proposedRevision, overflow) = current.revision.addingReportingOverflow(1)
        guard !overflow else {
            throw PlanProposalServiceError.revisionOverflow
        }
        let proposedPlan = SelectedDayPlan(
            date: request.date,
            revision: proposedRevision,
            blocks: proposedBlocks
        )
        do {
            try proposedPlan.validate(within: workday)
        } catch let error as SelectedDayPlanValidationError {
            throw PlanProposalServiceError.invalidPlan(error)
        }

        let summary = PlanProposalSummary(
            date: request.date,
            baseRevision: current.revision,
            operation: request.operation,
            changes: changes(
                operation: request.operation,
                before: current.blocks,
                after: proposedBlocks,
                targetID: request.block.id
            ),
            workday: workday
        )
        guard !summary.isNoChange else {
            return PlanProposal(id: nil, hash: nil, summary: summary)
        }

        let record = PlanProposalRecord(
            id: makeID(),
            request: request,
            baseRevision: current.revision,
            proposedBlocks: proposedBlocks,
            summary: summary
        )
        let hash = try proposalHash(for: record)
        try proposalStore.save(try Self.encodeRecord(record), id: record.id)
        return PlanProposal(id: record.id, hash: hash, summary: summary)
    }

    /// Pure, conservative envelope inspection for a stored proposal copy.
    /// Returns the existing codec's canonical bytes, allowing the caller to
    /// reject ignored fields. This does not load/apply a proposal, verify its
    /// provenance/hash against a receipt, or establish history retention safety.
    /// The stricter evidence checks deliberately do not change apply semantics.
    public static func inspectStoredEnvelope(
        from data: Data, expectedID: UUID
    ) throws -> Data {
        let record = try JSONDecoder().decode(PlanProposalRecord.self, from: data)
        guard record.id == expectedID,
              record.request.date.isValid,
              record.request.operation.isSupportedInM2,
              record.summary.date == record.request.date,
              record.summary.baseRevision == record.baseRevision,
              record.summary.operation == record.request.operation,
              (0..<(Int.max - 1)).contains(record.baseRevision),
              record.summary.changes.count == 1,
              let change = record.summary.changes.first,
              change.after == record.request.block,
              record.proposedBlocks.contains(record.request.block),
              !record.summary.isNoChange,
              record.summary == PlanProposalSummary(
                date: record.request.date, baseRevision: record.baseRevision,
                operation: record.request.operation, changes: record.summary.changes,
                workday: record.summary.workday
              ) else { throw PlanProposalServiceError.invalidProposal }
        try SelectedDayPlan(date: record.request.date, revision: record.baseRevision + 1,
                            blocks: record.proposedBlocks).validate(within: record.summary.workday)
        if let before = change.before {
            try SelectedDayPlan(date: record.request.date, revision: record.baseRevision,
                                blocks: [before]).validate()
        }
        switch record.request.operation {
        case .create:
            guard change.before == nil else { throw PlanProposalServiceError.invalidProposal }
        case .edit:
            guard change.before?.id == record.request.block.id else { throw PlanProposalServiceError.invalidProposal }
        case .move:
            guard let before = change.before, before.id == record.request.block.id,
                  before.kind == record.request.block.kind,
                  before.note == record.request.block.note,
                  before.startPolicyOverride == record.request.block.startPolicyOverride,
                  before.askFirstGraceOverride == record.request.block.askFirstGraceOverride
            else { throw PlanProposalServiceError.invalidProposal }
        default:
            throw PlanProposalServiceError.invalidProposal
        }
        return try encodeRecord(record)
    }

    @discardableResult
    public func apply(
        proposalID: UUID,
        hash: String,
        confirmationAcknowledged: Bool
    ) throws -> PlanProposalApplication {
        guard confirmationAcknowledged else {
            throw PlanProposalServiceError.confirmationRequired
        }
        return try gated(writeGate) {
            try applyUngated(proposalID: proposalID, hash: hash, confirmationAcknowledged: true)
        }
    }

    private func applyUngated(
        proposalID: UUID,
        hash: String,
        confirmationAcknowledged: Bool
    ) throws -> PlanProposalApplication {
        guard confirmationAcknowledged else {
            throw PlanProposalServiceError.confirmationRequired
        }
        guard let data = try proposalStore.load(id: proposalID) else {
            throw PlanProposalServiceError.proposalNotFound(proposalID)
        }
        let record: PlanProposalRecord
        do {
            record = try JSONDecoder().decode(PlanProposalRecord.self, from: data)
        } catch {
            throw PlanProposalServiceError.invalidProposal
        }
        guard record.id == proposalID else {
            throw PlanProposalServiceError.invalidProposal
        }
        try validateAuthorizedDate(record.request.date)
        guard try proposalHash(for: record) == hash else {
            throw PlanProposalServiceError.proposalHashMismatch
        }

        let plan: SelectedDayPlan
        do {
            plan = try planService.save(
                blocks: record.proposedBlocks,
                for: record.request.date,
                expectedRevision: record.baseRevision,
                within: record.summary.workday
            )
        } catch PlanCommandServiceError.staleRevision,
            PlanCommandServiceError.nonCanonicalWorkday
        {
            throw PlanProposalServiceError.staleProposal
        } catch let error as PlanCommandServiceError {
            switch error {
            case let .invalidPlan(validation):
                throw PlanProposalServiceError.invalidPlan(validation)
            case .revisionOverflow:
                throw PlanProposalServiceError.revisionOverflow
            case .pastTimeReadOnly:
                throw PlanProposalServiceError.pastTimeReadOnly
            case .staleRevision, .nonCanonicalWorkday:
                throw PlanProposalServiceError.staleProposal
            }
        }
        let cleanupPending: Bool
        do {
            try proposalStore.remove(id: proposalID)
            cleanupPending = false
        } catch {
            // The plan is already atomically committed. Returning its applied
            // result is safer than reporting a false rejection that could
            // invite a retry; a retained proposal will fail stale on reapply.
            cleanupPending = true
        }
        return PlanProposalApplication(
            plan: plan,
            summary: record.summary,
            proposalCleanupPending: cleanupPending
        )
    }

    private func applying(
        _ request: PlanChangeRequest,
        to blocks: [SelectedDayPlanBlock]
    ) throws -> [SelectedDayPlanBlock] {
        switch request.operation {
        case .create:
            guard !blocks.contains(where: { $0.id == request.block.id }) else {
                throw PlanProposalServiceError.blockAlreadyExists(request.block.id)
            }
            return blocks + [request.block]
        case .edit:
            guard blocks.contains(where: { $0.id == request.block.id }) else {
                throw PlanProposalServiceError.blockNotFound(request.block.id)
            }
            return blocks.map { block in
                block.id == request.block.id ? request.block : block
            }
        case .move:
            guard let existing = blocks.first(where: {
                $0.id == request.block.id
            }) else {
                throw PlanProposalServiceError.blockNotFound(request.block.id)
            }
            guard existing.kind == request.block.kind,
                  existing.note == request.block.note,
                  existing.startPolicyOverride
                    == request.block.startPolicyOverride,
                  existing.askFirstGraceOverride
                    == request.block.askFirstGraceOverride
            else {
                throw PlanProposalServiceError.invalidMove(request.block.id)
            }
            return blocks.map { block in
                block.id == request.block.id ? request.block : block
            }
        case .delete, .workdayChange, .startSession, .endSession,
            .pauseSession, .skipSession, .extendSession:
            throw PlanProposalServiceError.unsupportedOperation(
                request.operation
            )
        }
    }

    private func changes(
        operation: PlanChangeOperation,
        before: [SelectedDayPlanBlock],
        after: [SelectedDayPlanBlock],
        targetID: UUID
    ) -> [PlanProposalBlockChange] {
        let original = before.first(where: { $0.id == targetID })
        let replacement = after.first(where: { $0.id == targetID })
        return [PlanProposalBlockChange(before: original, after: replacement)]
    }

    private func proposalHash(for record: PlanProposalRecord) throws -> String {
        let digest = SHA256.hash(data: try Self.encodeRecord(record))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func encodeRecord(_ record: PlanProposalRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(record)
    }

    private func validateAuthorizedDate(
        _ date: SelectedDayPlanDate
    ) throws {
        guard authorizesDate(date) else {
            throw PlanProposalServiceError.unsupportedDate(date)
        }
    }
}

public enum PlanChangeOperation: String, Codable, Equatable, Sendable {
    case create
    case edit
    case move
    case delete
    case workdayChange
    case startSession
    case endSession
    case pauseSession
    case skipSession
    case extendSession

    public var isSupportedInM2: Bool {
        switch self {
        case .create, .edit, .move:
            true
        case .delete, .workdayChange, .startSession, .endSession,
            .pauseSession, .skipSession, .extendSession:
            false
        }
    }
}

public struct PlanChangeRequest: Codable, Equatable, Sendable {
    public let date: SelectedDayPlanDate
    public let operation: PlanChangeOperation
    public let block: SelectedDayPlanBlock

    public init(
        date: SelectedDayPlanDate,
        operation: PlanChangeOperation,
        block: SelectedDayPlanBlock
    ) {
        self.date = date
        self.operation = operation
        self.block = block
    }
}

public struct PlanProposalInspection: Codable, Equatable, Sendable {
    public let plan: SelectedDayPlan
    public let workday: SelectedDayPlanWorkday
    public let supportedOperations: [PlanChangeOperation]
}

public struct PlanProposalBlockChange: Codable, Equatable, Sendable {
    public let before: SelectedDayPlanBlock?
    public let after: SelectedDayPlanBlock?
}

public struct PlanProposalSummary: Codable, Equatable, Sendable {
    public let date: SelectedDayPlanDate
    public let baseRevision: Int
    public let operation: PlanChangeOperation
    public let changes: [PlanProposalBlockChange]
    public let workday: SelectedDayPlanWorkday
    public let netAdded: Int
    public let netChanged: Int
    public let netMoved: Int
    public let isNoChange: Bool
    public let constraints: PlanProposalConstraintResult

    init(
        date: SelectedDayPlanDate,
        baseRevision: Int,
        operation: PlanChangeOperation,
        changes: [PlanProposalBlockChange],
        workday: SelectedDayPlanWorkday
    ) {
        self.date = date
        self.baseRevision = baseRevision
        self.operation = operation
        self.changes = changes
        self.workday = workday
        netAdded = changes.filter { $0.before == nil && $0.after != nil }.count
        netChanged = operation == .edit
            ? changes.filter { $0.before != $0.after }.count
            : 0
        netMoved = operation == .move
            ? changes.filter { $0.before != $0.after }.count
            : 0
        isNoChange = changes.allSatisfy { $0.before == $0.after }
        constraints = .satisfied
    }
}

public struct PlanProposalConstraintResult: Codable, Equatable, Sendable {
    public let isValid: Bool
    public let detail: String

    public static let satisfied = Self(
        isValid: true,
        detail: "validated_within_canonical_workday"
    )
}

public struct PlanProposal: Codable, Equatable, Sendable {
    public let id: UUID?
    public let hash: String?
    public let summary: PlanProposalSummary
}

public struct PlanProposalApplication: Codable, Equatable, Sendable {
    public let plan: SelectedDayPlan
    public let summary: PlanProposalSummary
    /// `true` means the write succeeded but best-effort removal of its
    /// immutable proposal record failed. Reapplying it is still stale-safe.
    public let proposalCleanupPending: Bool
}

public enum PlanProposalServiceError: Error, Equatable, Sendable {
    case unsupportedOperation(PlanChangeOperation)
    case blockNotFound(UUID)
    case blockAlreadyExists(UUID)
    case invalidMove(UUID)
    case invalidPlan(SelectedDayPlanValidationError)
    case confirmationRequired
    case proposalNotFound(UUID)
    case invalidProposal
    case proposalHashMismatch
    case staleProposal
    case revisionOverflow
    case unsupportedDate(SelectedDayPlanDate)
    case pastTimeReadOnly
}

private struct PlanProposalRecord: Codable, Equatable, Sendable {
    let id: UUID
    let request: PlanChangeRequest
    let baseRevision: Int
    let proposedBlocks: [SelectedDayPlanBlock]
    let summary: PlanProposalSummary
}

public protocol PlanProposalStoring: Sendable {
    func load(id: UUID) throws -> Data?
    func save(_ data: Data, id: UUID) throws
    func remove(id: UUID) throws
}

public struct FilePlanProposalStore: PlanProposalStoring, Sendable {
    public let rootURL: URL

    public init(rootURL: URL) {
        self.rootURL = rootURL
    }

    // Use the same proposals -> plans -> data layout as the authority lock.
    private var plansRootURL: URL { rootURL.deletingLastPathComponent() }
    private var dataRootURL: URL { plansRootURL.deletingLastPathComponent() }

    public func load(id: UUID) throws -> Data? {
        try StorageRootAdmission.requireCall(at: dataRootURL)
        let url = fileURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return try Data(contentsOf: url)
    }

    public func save(_ data: Data, id: UUID) throws {
        try StorageRootAdmission.requireCall(at: dataRootURL)
        try FileSelectedDayPlanStore.withAuthorityLock(
            at: plansRootURL
        ) {
            try FileManager.default.createDirectory(
                at: rootURL, withIntermediateDirectories: true
            )
            try data.write(to: fileURL(for: id), options: .atomic)
        }
    }

    public func remove(id: UUID) throws {
        try StorageRootAdmission.requireCall(at: dataRootURL)
        try FileSelectedDayPlanStore.withAuthorityLock(
            at: plansRootURL
        ) {
            let url = fileURL(for: id)
            guard FileManager.default.fileExists(atPath: url.path) else {
                return
            }
            try FileManager.default.removeItem(at: url)
        }
    }

    private func fileURL(for id: UUID) -> URL {
        rootURL.appending(
            path: "proposal-\(id.uuidString.lowercased()).json",
            directoryHint: .notDirectory
        )
    }
}
