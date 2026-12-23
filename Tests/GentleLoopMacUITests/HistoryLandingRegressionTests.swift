import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("G2 history integration")
struct HistoryLandingRegressionTests {
    @Test("Interrupted first setup can be kept intact while the user starts again")
    func interruptedFirstSetup() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "FirstSetup-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: parent) }
        let root = parent.appending(path: "Gentle Loop", directoryHint: .isDirectory)
        let first = try #require(try StorageRootAdmission.join(at: root, role: .application))
        let firstID = first.stamp.rootID
        let marker = Data("original setup data".utf8)
        try marker.write(to: root.appending(path: "saved-before-interruption"))
        try first.close()
        #expect(throws: StorageRootAdmissionError.incompleteFirstSetup) {
            _ = try StorageRootAdmission.join(at: root, role: .application)
        }
        #expect(throws: StorageRootAdmissionError.pending) {
            _ = try StorageRootAdmission.join(at: root, role: .command)
        }

        let kept = parent.appending(path: "Kept first setup", directoryHint: .isDirectory)
        let originalContents = try fm.subpathsOfDirectory(atPath: root.path).sorted()
        try fm.moveItem(at: root, to: kept)
        let fresh = try #require(try StorageRootAdmission.join(at: root, role: .application))
        defer { try? fresh.close() }
        #expect(fresh.stamp.rootID != firstID)
        let opened = try M3DataBootstrap.open(dataRootURL: root, now: Date(),
            fallbackTimeZone: TimeZone(secondsFromGMT: 0)!, makeID: UUID.init, admission: fresh)
        try opened.repository.shutdown()
        #expect(try fm.subpathsOfDirectory(atPath: kept.path).sorted() == originalContents)
        #expect(try Data(contentsOf: kept.appending(path: "saved-before-interruption")) == marker)
    }
}
