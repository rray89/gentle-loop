import Foundation
import Testing
@testable import GentleLoopMacUI

@Suite("Native global common-reader small-stack regression", .serialized)
struct M3NativeGlobalPolicyStackTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["GL_GLOBAL_POLICY_STACK_PROBE"] == "1"))
    func minimalAudit() throws {
        let manifest = try JSONDecoder().decode([String].self, from: Data(contentsOf: URL(fileURLWithPath: ProcessInfo.processInfo.environment["GL_GLOBAL_POLICY_READER_MANIFEST"]!)))
        FileHandle.standardError.write(Data("STACK_LAYOUT: context=\(MemoryLayout<M3NativeReceiptAuthority.ReplayContext>.size) askBuilder=\(MemoryLayout<M3NativeAskEpisode.Builder>.size) protectedBuilder=\(MemoryLayout<M3NativeProtectedRest.ProtectedBuilder>.size) receipt=\(MemoryLayout<M3NativeSessionReceipt>.size) commit=\(MemoryLayout<M3NativeSessionCommit>.size)\n".utf8))
        for path in manifest {
            let snapshot = try M3NativeWire.decode(M3DataSnapshot.self, Data(contentsOf: URL(fileURLWithPath: path)))
            let audit = try M3NativeReceiptAuthority.audit(snapshot)
            FileHandle.standardError.write(Data("STACK_MINIMAL_AUDIT:\(audit?.latest.command.operationID.uuidString ?? "nil")\n".utf8))
        }
    }
}
