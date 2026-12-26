#if DEBUG
import Darwin
import Foundation
import Synchronization

@testable import GentleLoopMacUI

/// Launch-check scopes for tests, deleted when the test process exits.
///
/// They cannot go earlier in general: an admitted executor holds its scope for
/// the whole life of the process, and helper processes read the same folder.
/// Set `GENTLE_LOOP_KEEP_TEST_SCOPES=1` to keep them and read their evidence.
enum OwnedTestScope {
    private static let created = Mutex<[String]>([])
    private static let deleteAtExit: Void = {
        guard ProcessInfo.processInfo.environment["GENTLE_LOOP_KEEP_TEST_SCOPES"] != "1" else { return }
        atexit { OwnedTestScope.deleteAll() }
    }()

    static func make() throws -> M3ExecutorLaunchScope {
        _ = deleteAtExit
        let scope = try M3ExecutorLaunchScope.makeOwnedTestScope()
        created.withLock { $0.append(scope.directory.path) }
        return scope
    }

    private static func deleteAll() {
        for path in created.withLock({ $0 }) { try? FileManager.default.removeItem(atPath: path) }
    }
}
#endif
