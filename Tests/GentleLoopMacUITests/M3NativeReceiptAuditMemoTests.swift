#if DEBUG
import Foundation
import Testing
import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Native receipt audit reuse") @MainActor
struct M3NativeReceiptAuditMemoTests {
    private func counting<T>(_ body: () throws -> T) rethrows -> (T, calls: Int, replays: Int) {
        let probe = M3NativeReceiptAuthority.AuditProbe()
        let value = try M3NativeReceiptAuthority.$auditProbeForTesting.withValue(probe) { try body() }
        return (value, probe.calls, probe.replays)
    }

    private func replacingCommitPayload(in s: M3DataSnapshot, _ change: (Data) -> Data) throws -> M3DataSnapshot {
        let index = try #require(s.actionEvents.lastIndex { $0.kind == M3NativeWire.commitKind })
        var events = s.actionEvents
        let e = events[index]
        events[index] = .init(eventID: e.eventID, idempotencyKey: e.idempotencyKey, occurredAt: e.occurredAt,
                              kind: e.kind, payload: change(try #require(e.payload)))
        return .init(plannedOccurrences: s.plannedOccurrences, actualIntervals: s.actualIntervals, runtime: s.runtime,
            quarantine: s.quarantine, planDocuments: s.planDocuments, reminderDocuments: s.reminderDocuments,
            actionReceipts: s.actionReceipts, lifecycleIntervals: s.lifecycleIntervals, actionEvents: events,
            deviceIdentities: s.deviceIdentities, retentionState: s.retentionState, planProposals: s.planProposals)
    }

    @Test("An unchanged journal reuses its accepted audit; a newer journal replays in full")
    func reuseOnlyForEqualSnapshot() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        _ = try f.owner.beginOrRecover()
        let first = try f.repository.loadSnapshot()
        let (accepted, _, firstReplays) = try counting { try #require(try M3NativeReceiptAuthority.audit(first)) }
        #expect(firstReplays <= 1)
        let (again, calls, replays) = try counting { try #require(try M3NativeReceiptAuthority.audit(f.repository.loadSnapshot())) }
        #expect(calls == 1 && replays == 0)
        #expect(again.latestDigest == accepted.latestDigest && again.latest == accepted.latest)

        f.clock.now = f.clock.now.addingTimeInterval(60); f.clock.seconds += 60
        // The write's own publication must replay the newer journal in full.
        let (_, _, closeReplays) = try counting { try f.owner.cleanClose() }
        #expect(closeReplays >= 1)
        let newer = try f.repository.loadSnapshot()
        #expect(newer != first)
        let next = try #require(try M3NativeReceiptAuthority.audit(newer))
        #expect(next.latestDigest != accepted.latestDigest && next.receipts.count == accepted.receipts.count + 1)
    }

    @Test("A tampered copy of an accepted journal is still rejected, every time")
    func tamperedJournalNotMasked() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        _ = try f.owner.beginOrRecover()
        let original = try f.repository.loadSnapshot()
        _ = try #require(try M3NativeReceiptAuthority.audit(original))
        // Same counts and revision as the accepted entry; only payload bytes differ.
        let padded = try replacingCommitPayload(in: original) { $0 + Data(" ".utf8) }
        let flipped = try replacingCommitPayload(in: original) { data in
            var bytes = [UInt8](data)
            if let i = bytes.lastIndex(where: { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "8") }) { bytes[i] += 1 }
            return Data(bytes)
        }
        for tampered in [padded, flipped] {
            #expect(tampered != original)
            for _ in 0..<2 {
                let (_, _, replays) = counting {
                    #expect(throws: (any Error).self) { _ = try M3NativeReceiptAuthority.audit(tampered) }
                }
                #expect(replays == 1)
            }
        }
        let (_, _, replays) = try counting { try #require(try M3NativeReceiptAuthority.audit(original)) }
        #expect(replays == 0)
    }

    private func outcome(_ body: () throws -> M3NativeReceiptAuthority?) -> String {
        do { return try body().map { "accepted \($0.latestDigest) receipts \($0.receipts.count)" } ?? "not native" }
        catch { return "rejected \(error)" }
    }

    private func replacingOccurrenceZone(in s: M3DataSnapshot, with zone: String) throws -> M3DataSnapshot {
        var occurrences = s.plannedOccurrences
        let o = try #require(occurrences.first)
        occurrences[0] = .init(occurrenceID: o.occurrenceID, dateKey: o.dateKey, planRevision: o.planRevision, kind: o.kind,
                               startsAt: o.startsAt, endsAt: o.endsAt, anchorTimeZoneIdentifier: zone)
        return .init(plannedOccurrences: occurrences, actualIntervals: s.actualIntervals, runtime: s.runtime,
            quarantine: s.quarantine, planDocuments: s.planDocuments, reminderDocuments: s.reminderDocuments,
            actionReceipts: s.actionReceipts, lifecycleIntervals: s.lifecycleIntervals, actionEvents: s.actionEvents,
            deviceIdentities: s.deviceIdentities, retentionState: s.retentionState, planProposals: s.planProposals)
    }

    @Test("A changed or unavailable time zone database gets the uncached replay's verdict, not the accepted one")
    func databaseChangeMatchesUncachedReplay() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        _ = try f.owner.beginOrRecover()
        let snapshot = try f.repository.loadSnapshot()
        let system = try #require(M3SelectedDayResolutionDatabase.system.sample())
        let accepted = outcome { try M3NativeReceiptAuthority.audit(snapshot) }
        #expect(accepted.hasPrefix("accepted"))
        let (_, _, warm) = counting { _ = outcome { try M3NativeReceiptAuthority.audit(snapshot) } }
        #expect(warm == 0)
        for observed: String? in [system + "-next", nil, "  "] {
            M3SelectedDayResolutionDatabase.$systemObservationForTesting.withValue({ observed }) {
                let cold = outcome { try M3NativeReceiptAuthority.uncachedAuditForTesting(snapshot) }
                let (reused, _, replays) = counting { outcome { try M3NativeReceiptAuthority.audit(snapshot) } }
                #expect(reused == cold, "database \(String(describing: observed))")
                #expect(cold != accepted && replays == 1)
                // A rejected or unavailable observation is never remembered.
                let (_, _, again) = counting { _ = outcome { try M3NativeReceiptAuthority.audit(snapshot) } }
                #expect(again == 1)
            }
        }
        // The same version as the accepted replay still reuses it.
        M3SelectedDayResolutionDatabase.$systemObservationForTesting.withValue({ system }) {
            let (same, _, replays) = counting { outcome { try M3NativeReceiptAuthority.audit(snapshot) } }
            #expect(same == accepted && replays == 0)
        }
    }

    @Test("Reuse follows the exact encoded journal: equal representations hit, canonical-only equality does not")
    func exactRepresentationWitness() throws {
        let f = try NativeSessionFixture()
        defer { f.close() }
        _ = try f.owner.beginOrRecover()
        let snapshot = try f.repository.loadSnapshot()
        let accepted = outcome { try M3NativeReceiptAuthority.audit(snapshot) }
        #expect(accepted.hasPrefix("accepted"))

        // A decoded copy has new storage for every string, date and payload.
        let decoded = try JSONDecoder().decode(M3DataSnapshot.self, from: M3NativeWire.encode(snapshot))
        let (warm, _, replays) = counting { outcome { try M3NativeReceiptAuthority.audit(decoded) } }
        #expect(warm == outcome { try M3NativeReceiptAuthority.uncachedAuditForTesting(decoded) })
        #expect(warm == accepted && replays == 0)

        // Composed and decomposed text: equal to String ==, different bytes
        // in every digest the replay computes.
        let composed = try replacingOccurrenceZone(in: snapshot, with: "Europe/Z\u{FC}rich")
        let decomposed = try replacingOccurrenceZone(in: snapshot, with: "Europe/Zu\u{308}rich")
        #expect(composed == decomposed)
        #expect(try M3NativeReceiptAuthority.planDigest(composed, keepingLocks: false)
                != M3NativeReceiptAuthority.planDigest(decomposed, keepingLocks: false))
        let a = try #require(M3NativeReceiptAuthority.reuseRepresentationForTesting(composed))
        let b = try #require(M3NativeReceiptAuthority.reuseRepresentationForTesting(decomposed))
        #expect(a != b)
        for variant in [composed, decomposed, composed] {
            let cold = outcome { try M3NativeReceiptAuthority.uncachedAuditForTesting(variant) }
            let (reused, _, replays) = counting { outcome { try M3NativeReceiptAuthority.audit(variant) } }
            #expect(reused == cold && replays == 1)
        }
    }
}
#endif
