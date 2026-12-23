import Foundation

enum M3AuxiliaryFileMutationError: Error, Equatable {
    case callerHeldAuthority
}

/// Serializes the two auxiliary file stores with the inventory reader's M3
/// lease. Bodies are synchronous file operations only: no repository/context
/// calls, actor hops, legacy lock acquisition, or higher-level transactions.
enum M3AuxiliaryFileMutation {
    static func withLock<T>(for fileURL: URL, _ operation: () throws -> T) throws -> T {
        // M3AuthorityLock's recursive depth is thread-local, not root-bound.
        // Refuse both same-root and foreign-root callers rather than borrowing
        // a lease or introducing a nested authority/context lock order.
        guard !M3AuthorityLock.isHeldByCurrentThread else {
            throw M3AuxiliaryFileMutationError.callerHeldAuthority
        }
        return try M3AuthorityLock.withLock(at: fileURL.deletingLastPathComponent(), operation)
    }
}
