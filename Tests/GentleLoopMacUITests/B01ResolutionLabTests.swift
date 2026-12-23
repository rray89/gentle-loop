#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("B01 isolated resolution Lab", .serialized) @MainActor
struct B01ResolutionLabTests {
    @Test("travel and real repository reopen retain every persisted fact")
    func travelAndReopen() throws {
        let session = try M3B01ResolutionLabSession.openIsolated()
        defer { remove(session) }
        let original = session.snapshot
        #expect(session.plan.resolutionEvidence?.anchorTimeZoneIdentifier == "America/Vancouver")
        #expect(session.plan.resolutionEvidence?.timeZoneDatabaseVersion == TimeZone.timeZoneDataVersion)
        #expect(session.plan.resolutionEvidence?.version == 1)
        #expect(session.timeline?.planned.count == 1)
        try session.simulateTokyoDevice()
        #expect(session.deviceTimeZone.identifier == "Asia/Tokyo")
        #expect(session.snapshot == original)
        try session.reopenAndVerify()
        #expect(session.snapshot == original)
        #expect(try session.planService.load(for: M3B01ResolutionLabScenario.date) == session.plan)
        #expect(session.plan.immutableBlockIDs.isEmpty)
    }

    @Test("legal edits, stale refusal and empty-plan reopen retain the Vancouver anchor")
    func editDeleteAndReadd() throws {
        let session = try M3B01ResolutionLabSession.openIsolated()
        defer { remove(session) }
        let original = session.plan
        let occurrence = try #require(session.occurrences.first)
        try session.simulateTokyoDevice()
        try session.editFutureNote()
        #expect(session.plan.revision == original.revision + 1)
        #expect(session.plan.blocks.first?.id == original.blocks.first?.id)
        #expect(session.occurrences.first?.startsAt == occurrence.startsAt)
        let beforeStale = session.snapshot
        try session.tryStaleWorkdaySave()
        #expect(session.snapshot == beforeStale)
        try session.deleteLastBlock()
        #expect(session.plan.blocks.isEmpty)
        #expect(session.snapshot.plannedOccurrences.isEmpty)
        #expect(session.plan.resolutionEvidence == original.resolutionEvidence)
        #expect(session.plan.tombstonedBlockIDs.contains(occurrence.occurrenceID))
        let empty = session.snapshot
        try session.reopenAndVerify()
        #expect(session.snapshot == empty)
        try session.addFutureBlock()
        #expect(session.plan.resolutionEvidence == original.resolutionEvidence)
        #expect(session.occurrences.first?.occurrenceID != occurrence.occurrenceID)
        #expect(session.occurrences.first?.startsAt == occurrence.startsAt)
        #expect(session.occurrences.first?.endsAt == occurrence.endsAt)
        #expect(session.occurrences.first?.anchorTimeZoneIdentifier == "America/Vancouver")
    }

    @Test("separate Tokyo authority resolves the same wall time without touching Vancouver")
    func separateTokyoAuthority() throws {
        let session = try M3B01ResolutionLabSession.openIsolated()
        defer { remove(session) }
        let original = session.snapshot
        try session.loadTokyoExample()
        let tokyo = try #require(session.tokyoExample)
        #expect(tokyo.storeURL.deletingLastPathComponent() != session.rootURL)
        #expect(tokyo.plan.date == session.plan.date)
        #expect(tokyo.plan.blocks.first?.startMinute == session.plan.blocks.first?.startMinute)
        #expect(tokyo.plan.blocks.first?.endMinute == session.plan.blocks.first?.endMinute)
        #expect(tokyo.occurrence.startsAt != session.referenceOccurrence.startsAt)
        #expect(tokyo.plan.resolutionEvidence?.anchorTimeZoneIdentifier == "Asia/Tokyo")
        #expect(session.snapshot == original)
        try session.reopenAndVerify()
        #expect(session.snapshot == original)
    }

    private func remove(_ session: M3B01ResolutionLabSession) {
        try? session.close()
        try? FileManager.default.removeItem(at: session.rootURL)
        if let tokyo = session.tokyoExample {
            try? FileManager.default.removeItem(at: tokyo.storeURL.deletingLastPathComponent())
        }
    }
}
#endif
