import Foundation

// Gentle Loop no longer sells or checks access. These types only describe the
// `entitlement-v1.json` file, diagnostics and session records that earlier
// builds wrote, so existing data folders still open, reset and clear.

public enum EntitlementProduct:
    String,
    CaseIterable,
    Codable,
    Equatable,
    Sendable
{
    case trial = "com.gentleloop.trial.sevenday"
    case fullUnlock = "com.gentleloop.fullunlock"

    public var productID: String {
        rawValue
    }

    public init?(productID: String) {
        self.init(rawValue: productID)
    }
}

/// A forward-compatible StoreKit environment value.
public struct EntitlementEnvironment:
    RawRepresentable,
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    public static let production = Self(rawValue: "Production")
    public static let sandbox = Self(rawValue: "Sandbox")
    public static let xcode = Self(rawValue: "Xcode")

    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }
}

/// Identifies one app-specific StoreKit account/environment partition.
///
/// The app transaction identifier is persisted only in the entitlement cache.
/// It must never be logged, displayed, measured, or exported.
public struct EntitlementPartitionID:
    Codable,
    Equatable,
    Hashable,
    Sendable
{
    public let environment: EntitlementEnvironment
    public let appTransactionID: String

    public init(
        environment: EntitlementEnvironment,
        appTransactionID: String
    ) {
        self.environment = environment
        self.appTransactionID = appTransactionID
    }
}

public enum EntitlementOwnership:
    String,
    Codable,
    Equatable,
    Sendable
{
    case purchased
    case familyShared
}

/// Minimal fields derived from a cryptographically verified StoreKit
/// transaction. The signed payload itself is deliberately not exposed to UI,
/// diagnostics, history, or support export.
public struct VerifiedEntitlementEvidence:
    Codable,
    Equatable,
    Sendable
{
    public let partitionID: EntitlementPartitionID
    public let transactionID: UInt64
    public let originalID: UInt64
    public let productID: String
    public let originalPurchaseDate: Date
    public let purchaseDate: Date
    public let signedDate: Date
    public let revocationDate: Date?
    public let ownership: EntitlementOwnership
    public let digest: String

    public init(
        partitionID: EntitlementPartitionID,
        transactionID: UInt64,
        originalID: UInt64,
        productID: String,
        originalPurchaseDate: Date,
        purchaseDate: Date,
        signedDate: Date,
        revocationDate: Date?,
        ownership: EntitlementOwnership,
        digest: String
    ) {
        self.partitionID = partitionID
        self.transactionID = transactionID
        self.originalID = originalID
        self.productID = productID
        self.originalPurchaseDate = originalPurchaseDate
        self.purchaseDate = purchaseDate
        self.signedDate = signedDate
        self.revocationDate = revocationDate
        self.ownership = ownership
        self.digest = digest
    }
}

public struct EntitlementPartitionRecord:
    Codable,
    Equatable,
    Sendable
{
    public let id: EntitlementPartitionID
    public var evidence: [VerifiedEntitlementEvidence]
    public var earliestTrialOriginalPurchaseDate: Date?
    public var trialWasCurrentAtLastReconciliation: Bool?
    public var fullUnlockResolvedAbsent: Bool
    public var lastVerifiedAt: Date?
    public var lastCompletedReconciliationAt: Date?

    public init(
        id: EntitlementPartitionID,
        evidence: [VerifiedEntitlementEvidence] = [],
        earliestTrialOriginalPurchaseDate: Date? = nil,
        trialWasCurrentAtLastReconciliation: Bool? = nil,
        fullUnlockResolvedAbsent: Bool = false,
        lastVerifiedAt: Date? = nil,
        lastCompletedReconciliationAt: Date? = nil
    ) {
        self.id = id
        self.evidence = evidence
        self.earliestTrialOriginalPurchaseDate =
            earliestTrialOriginalPurchaseDate
        self.trialWasCurrentAtLastReconciliation =
            trialWasCurrentAtLastReconciliation
        self.fullUnlockResolvedAbsent = fullUnlockResolvedAbsent
        self.lastVerifiedAt = lastVerifiedAt
        self.lastCompletedReconciliationAt =
            lastCompletedReconciliationAt
    }
}

public struct EntitlementLedger:
    Codable,
    Equatable,
    Sendable
{
    public static let currentSchemaVersion = 1
    public static let empty = EntitlementLedger(
        partitions: [],
        greatestTrustedWallTime: nil
    )

    public let schemaVersion: Int
    public var partitions: [EntitlementPartitionRecord]
    public var greatestTrustedWallTime: Date?

    public init(
        partitions: [EntitlementPartitionRecord],
        greatestTrustedWallTime: Date?
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.partitions = partitions
        self.greatestTrustedWallTime = greatestTrustedWallTime
    }

    public func partition(
        _ id: EntitlementPartitionID
    ) -> EntitlementPartitionRecord? {
        partitions.first { $0.id == id }
    }
}

public enum EntitlementValidationError:
    Error,
    Equatable,
    Sendable
{
    case invalidSchema
    case invalidPartition
    case partitionMismatch
    case unknownProduct
    case invalidEvidence
    case duplicatePartition
}

public enum EntitlementLedgerValidator {
    public static func validate(_ ledger: EntitlementLedger) throws {
        guard ledger.schemaVersion == EntitlementLedger.currentSchemaVersion
        else {
            throw EntitlementValidationError.invalidSchema
        }
        guard
            Set(ledger.partitions.map(\.id)).count
                == ledger.partitions.count
        else {
            throw EntitlementValidationError.duplicatePartition
        }
        if let highWater = ledger.greatestTrustedWallTime,
           !isFinite(highWater)
        {
            throw EntitlementValidationError.invalidEvidence
        }
        for partition in ledger.partitions {
            guard isValid(partition.id) else {
                throw EntitlementValidationError.invalidPartition
            }
            if
                let earliest =
                    partition.earliestTrialOriginalPurchaseDate,
                !isFinite(earliest)
            {
                throw EntitlementValidationError.invalidEvidence
            }
            if
                let last = partition.lastVerifiedAt,
                !isFinite(last)
            {
                throw EntitlementValidationError.invalidEvidence
            }
            if
                let last = partition.lastCompletedReconciliationAt,
                !isFinite(last)
            {
                throw EntitlementValidationError.invalidEvidence
            }
            for evidence in partition.evidence {
                guard evidence.partitionID == partition.id else {
                    throw EntitlementValidationError.partitionMismatch
                }
                try validate(evidence)
            }
            let familyKeys = partition.evidence.map {
                EvidenceFamilyKey(
                    productID: $0.productID,
                    originalID: $0.originalID
                )
            }
            guard Set(familyKeys).count == familyKeys.count else {
                throw EntitlementValidationError.invalidEvidence
            }
        }
    }

    private static func validate(
        _ evidence: VerifiedEntitlementEvidence
    ) throws {
        guard EntitlementProduct(productID: evidence.productID) != nil
        else {
            throw EntitlementValidationError.unknownProduct
        }
        guard
            isValid(evidence.partitionID),
            evidence.transactionID > 0,
            evidence.originalID > 0,
            isFinite(evidence.originalPurchaseDate),
            isFinite(evidence.purchaseDate),
            isFinite(evidence.signedDate),
            evidence.revocationDate.map(isFinite) ?? true,
            !evidence.digest.isEmpty,
            evidence.digest.utf8.count <= 256
        else {
            throw EntitlementValidationError.invalidEvidence
        }
    }

    private static func isValid(
        _ id: EntitlementPartitionID
    ) -> Bool {
        !id.environment.rawValue.isEmpty
            && !id.appTransactionID.isEmpty
            && id.environment.rawValue.utf8.count <= 128
            && id.appTransactionID.utf8.count <= 256
    }

    private static func isFinite(_ date: Date) -> Bool {
        date.timeIntervalSinceReferenceDate.isFinite
    }

    private struct EvidenceFamilyKey: Hashable {
        let productID: String
        let originalID: UInt64
    }
}

public enum StoreKitErrorCategory:
    String,
    Codable,
    Equatable,
    Sendable
{
    case network
    case notAvailable
    case verification
    case configuration
    case system
    case unknown
}

public enum AccessRestrictionReason:
    Equatable,
    Sendable
{
    case accessRestricted
    case entitlementExpired

    var terminalReason: TerminalReason {
        switch self {
        case .accessRestricted:
            .accessRestricted
        case .entitlementExpired:
            .entitlementExpired
        }
    }
}
