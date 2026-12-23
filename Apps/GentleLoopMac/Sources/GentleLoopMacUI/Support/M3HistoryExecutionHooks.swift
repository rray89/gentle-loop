import Foundation

/// Owned subprocess fault observation only. The callback receives metadata or
/// the original owner's bounded child capability, never an admission permit.
/// Ordinary calls have no hook. Release has no callback and emit is inert.
struct M3HistoryExecutionHooks: Sendable {
    enum WritePoint: String, Sendable { case opened, written, synced, renamed, durable }
    enum Event: Sendable {
        case bound(operationID: UUID, childReceipt: Data)
        case write(path: String, point: WritePoint)
        case removed(path: String)
        case directorySync(path: String)
        case authoritySaved, completed, ready
    }
    #if DEBUG
    let observe: @Sendable (Event) throws -> Void
    #endif
    func emit(_ event: Event) throws {
        #if DEBUG
        try observe(event)
        #endif
    }
}
