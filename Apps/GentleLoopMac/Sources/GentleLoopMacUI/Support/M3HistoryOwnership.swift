import Foundation

/// The execution engine accepts an established scope, never a bare data URL.
/// Debug examples and production roots mint their capabilities independently.
protocol M3HistoryOwnership: Sendable {
    var root: URL { get }
    var managedRootID: UUID? { get }
    var managedEpoch: Int? { get }
    var manifestVersion: Int { get }
    func validate() throws
}
