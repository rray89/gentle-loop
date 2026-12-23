import Foundation
import Testing

@testable import GentleLoopCore

@Suite("Selected-day resolution evidence")
struct SelectedDayPlanResolutionEvidenceTests {
    private let day = SelectedDayPlanDate(year: 2026, month: 10, day: 12)
    private let evidence = SelectedDayPlanResolutionEvidence(
        anchorTimeZoneIdentifier: "America/Vancouver",
        timeZoneDatabaseVersion: "recorded-database-version"
    )
    private let workday = SelectedDayPlanWorkday(
        isEnabled: true, startMinute: 0, endMinute: 1_440
    )

    @Test("Legacy bare and schema-one/two payloads retain absent evidence")
    func legacyPayloadsRemainUncertified() throws {
        let raw = Data(legacyJSON.utf8)
        let plan = try JSONDecoder().decode(SelectedDayPlan.self, from: raw)
        #expect(plan.resolutionEvidence == nil)
        #expect(plan.blocks == [block()])
        #expect(plan.tombstonedBlockIDs.isEmpty)
        #expect(plan.immutableBlockIDs.isEmpty)
        let reencoded = try JSONEncoder().encode(plan)
        let object = try #require(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        #expect(object["resolutionEvidence"] == nil)
        #expect(try JSONDecoder().decode(SelectedDayPlan.self, from: reencoded) == plan)
        for schema in [1, 2] {
            let document = Data("{\"schemaVersion\":\(schema),\"plan\":\(legacyJSON)}".utf8)
            #expect(try FileSelectedDayPlanStore.decodePlan(from: document, expectedDate: day) == plan)
        }
        #expect(FileSelectedDayPlanStore.currentSchemaVersion == 2)
    }

    @Test("Supported evidence retains exact historical strings without registry lookup")
    func supportedHistoricalEvidenceRoundTripsExactly() throws {
        for anchor in ["US/Pacific", "Historical/Unregistered", " America/Vancouver "] {
            let recorded = SelectedDayPlanResolutionEvidence(
                anchorTimeZoneIdentifier: anchor,
                timeZoneDatabaseVersion: " historical-version \n"
            )
            let plan = SelectedDayPlan(
                date: day, revision: 4, blocks: [block()],
                tombstonedBlockIDs: [UUID()], immutableBlockIDs: [block().id],
                resolutionEvidence: recorded
            )
            try plan.validate()
            let decoded = try JSONDecoder().decode(
                SelectedDayPlan.self, from: JSONEncoder().encode(plan)
            )
            #expect(decoded == plan)
            #expect(decoded.resolutionEvidence?.version == 1)
            #expect(decoded.resolutionEvidence?.anchorTimeZoneIdentifier == anchor)
            #expect(decoded.resolutionEvidence?.timeZoneDatabaseVersion == " historical-version \n")
        }
        #expect(SelectedDayPlan(date: day, revision: 1, blocks: [], resolutionEvidence: evidence)
            != SelectedDayPlan(date: day, revision: 1, blocks: []))
    }

    @Test("Present null, malformed fields, and unknown v1 fields are rejected")
    func malformedEvidenceNeverBecomesAbsent() throws {
        let malformed = [
            "null", "[]", "{}",
            #"{"version":"1","anchorTimeZoneIdentifier":"America/Vancouver","timeZoneDatabaseVersion":"old"}"#,
            #"{"version":1,"timeZoneDatabaseVersion":"old"}"#,
            #"{"version":1,"anchorTimeZoneIdentifier":"America/Vancouver"}"#,
            #"{"version":1,"anchorTimeZoneIdentifier":42,"timeZoneDatabaseVersion":"old"}"#,
            #"{"version":1,"anchorTimeZoneIdentifier":"America/Vancouver","timeZoneDatabaseVersion":null}"#,
            #"{"version":1,"anchorTimeZoneIdentifier":"","timeZoneDatabaseVersion":"old"}"#,
            #"{"version":1,"anchorTimeZoneIdentifier":" \n\t","timeZoneDatabaseVersion":"old"}"#,
            #"{"version":1,"anchorTimeZoneIdentifier":"America/Vancouver","timeZoneDatabaseVersion":""}"#,
            #"{"version":1,"anchorTimeZoneIdentifier":"America/Vancouver","timeZoneDatabaseVersion":" \n\t"}"#,
            #"{"version":1,"anchorTimeZoneIdentifier":"America/Vancouver","timeZoneDatabaseVersion":"old","futureField":true}"#,
        ]
        for value in malformed {
            #expect(throws: SelectedDayPlanResolutionError.malformedEvidence) {
                try JSONDecoder().decode(SelectedDayPlan.self, from: planData(evidenceJSON: value))
            }
        }
    }

    @Test("Unsupported discriminator is typed and precedes payload validation")
    func unsupportedVersionRemainsDistinct() throws {
        for version in [0, 2, Int.max] {
            let raw = Data("{\"resolutionEvidence\":{\"version\":\(version),\"futureShape\":true}}".utf8)
            #expect(throws: SelectedDayPlanResolutionError.unsupportedEvidenceVersion(version)) {
                try JSONDecoder().decode(SelectedDayPlan.self, from: raw)
            }
        }
    }

    @Test("Constructor-based encoding and plan validation enforce the wire contract")
    func invalidConstructedEvidenceCannotBeWritten() throws {
        let unsupported = SelectedDayPlanResolutionEvidence(
            version: 2, anchorTimeZoneIdentifier: "America/Vancouver",
            timeZoneDatabaseVersion: "recorded"
        )
        let blank = SelectedDayPlanResolutionEvidence(
            anchorTimeZoneIdentifier: "America/Vancouver", timeZoneDatabaseVersion: " \t\n"
        )
        for (value, error) in [
            (unsupported, SelectedDayPlanResolutionError.unsupportedEvidenceVersion(2)),
            (blank, SelectedDayPlanResolutionError.malformedEvidence),
        ] {
            let plan = SelectedDayPlan(date: day, revision: 1, blocks: [], resolutionEvidence: value)
            #expect(throws: error) { try plan.validate() }
            #expect(throws: error) { try JSONEncoder().encode(plan) }
        }
    }

    @Test("Unsupported primary evidence cannot fall back to an older backup or be overwritten")
    func unsupportedPrimaryDoesNotUseBackup() throws {
        let fixture = try FileFixture(day: day)
        defer { fixture.remove() }
        let backup = try documentData(SelectedDayPlan(date: day, revision: 1, blocks: [block()]))
        let primary = Data(#"{"schemaVersion":2,"plan":{"resolutionEvidence":{"version":2,"futureShape":true}}}"#.utf8)
        try backup.write(to: fixture.backup)
        try primary.write(to: fixture.primary)
        #expect(throws: SelectedDayPlanResolutionError.unsupportedEvidenceVersion(2)) {
            try fixture.store.load(for: day)
        }
        #expect(throws: SelectedDayPlanResolutionError.unsupportedEvidenceVersion(2)) {
            try fixture.store.replace(SelectedDayPlan(date: day, revision: 2, blocks: []), expectedRevision: 1)
        }
        #expect(try Data(contentsOf: fixture.primary) == primary)
        #expect(try Data(contentsOf: fixture.backup) == backup)
    }

    @Test("Malformed present evidence cannot fall back to an older backup or be overwritten")
    func malformedPrimaryEvidenceDoesNotUseBackup() throws {
        let fixture = try FileFixture(day: day)
        defer { fixture.remove() }
        let backup = try documentData(SelectedDayPlan(date: day, revision: 1, blocks: [block()]))
        try backup.write(to: fixture.backup)
        let malformed = [
            "null",
            #"{"version":1,"timeZoneDatabaseVersion":"old"}"#,
            #"{"version":1,"anchorTimeZoneIdentifier":42,"timeZoneDatabaseVersion":"old"}"#,
            #"{"version":1,"anchorTimeZoneIdentifier":"America/Vancouver","timeZoneDatabaseVersion":"old","futureField":true}"#,
        ]
        for value in malformed {
            let planJSON = String(decoding: planData(evidenceJSON: value), as: UTF8.self)
            let primary = Data("{\"schemaVersion\":2,\"plan\":\(planJSON)}".utf8)
            try primary.write(to: fixture.primary)
            #expect(throws: SelectedDayPlanResolutionError.malformedEvidence) {
                try fixture.store.load(for: day)
            }
            #expect(throws: SelectedDayPlanResolutionError.malformedEvidence) {
                try fixture.store.replace(SelectedDayPlan(date: day, revision: 2, blocks: []), expectedRevision: 1)
            }
            #expect(try Data(contentsOf: fixture.primary) == primary)
            #expect(try Data(contentsOf: fixture.backup) == backup)
        }
    }

    @Test("Evidence-bearing file no-op returns the stored plan and preserves exact bytes")
    func evidenceFileNoOpPreservesBytes() throws {
        let fixture = try FileFixture(day: day)
        defer { fixture.remove() }
        let plan = SelectedDayPlan(date: day, revision: 3, blocks: [block()], resolutionEvidence: evidence)
        let source = try documentData(plan)
        try source.write(to: fixture.primary)
        #expect(try fixture.store.load(for: day) == plan)
        let returned = try fixture.store.replace(plan, expectedRevision: 3) { current in
            #expect(current == plan)
        }
        #expect(returned == plan)
        #expect(try Data(contentsOf: fixture.primary) == source)
        #expect(!FileManager.default.fileExists(atPath: fixture.backup.path))
        #expect(throws: SelectedDayPlanStoreError.staleRevision(expected: 2, actual: 3)) {
            try fixture.store.replace(plan, expectedRevision: 2)
        }
    }

    @Test("File authoring cannot attach, reuse, strip, or mutate resolution evidence")
    func evidenceFileMutationsAreRejected() throws {
        let fixture = try FileFixture(day: day)
        defer { fixture.remove() }
        let current = SelectedDayPlan(date: day, revision: 3, blocks: [block()], resolutionEvidence: evidence)
        let source = try documentData(current)
        try source.write(to: fixture.primary)
        let proposals = [
            SelectedDayPlan(date: day, revision: 4, blocks: [], resolutionEvidence: evidence),
            SelectedDayPlan(date: day, revision: 4, blocks: []),
            SelectedDayPlan(date: day, revision: 3, blocks: [block()]),
            SelectedDayPlan(date: day, revision: 3, blocks: [block()], tombstonedBlockIDs: [],
                            immutableBlockIDs: [block().id], resolutionEvidence: evidence),
        ]
        for proposed in proposals {
            #expect(throws: SelectedDayPlanResolutionError.resolutionAuthorityRequired) {
                try fixture.store.replace(proposed, expectedRevision: 3)
            }
            #expect(try Data(contentsOf: fixture.primary) == source)
            #expect(!FileManager.default.fileExists(atPath: fixture.backup.path))
        }
        let legacy = SelectedDayPlan(date: day, revision: 3, blocks: [block()])
        let legacySource = try documentData(legacy)
        try legacySource.write(to: fixture.primary)
        #expect(throws: SelectedDayPlanResolutionError.resolutionAuthorityRequired) {
            try fixture.store.replace(current, expectedRevision: 3)
        }
        #expect(try Data(contentsOf: fixture.primary) == legacySource)
    }

    @Test("Legacy file saves return committed content and retain the previous primary bytes")
    func legacyFileWritesKeepExistingBehavior() throws {
        let fixture = try FileFixture(day: day)
        defer { fixture.remove() }
        let empty = SelectedDayPlan.empty(for: day)
        #expect(try fixture.store.replace(empty, expectedRevision: 0) == empty)
        #expect(!FileManager.default.fileExists(atPath: fixture.primary.path))
        let first = SelectedDayPlan(date: day, revision: 1, blocks: [block()])
        #expect(try fixture.store.replace(first, expectedRevision: 0) == first)
        let source = try Data(contentsOf: fixture.primary)
        let next = SelectedDayPlan(date: day, revision: 2, blocks: [])
        #expect(try fixture.store.replace(next, expectedRevision: 1) == next)
        #expect(try fixture.store.load(for: day) == next)
        #expect(try Data(contentsOf: fixture.backup) == source)
        try Data("broken-primary".utf8).write(to: fixture.primary)
        #expect(try fixture.store.load(for: day) == first)
    }

    @Test("PlanCommandService returns the exact store result and carries prior evidence")
    func commandServiceUsesCommittedResult() throws {
        for isLegacy in [true, false] {
            let current = SelectedDayPlan(
                date: day, revision: 1, blocks: [], resolutionEvidence: isLegacy ? nil : evidence
            )
            let proposed = SelectedDayPlan(
                date: day, revision: 2, blocks: [block()], resolutionEvidence: current.resolutionEvidence
            )
            let committed = SelectedDayPlan(
                date: day, revision: 2, blocks: [block()], tombstonedBlockIDs: [],
                immutableBlockIDs: [block().id], resolutionEvidence: evidence
            )
            let service = PlanCommandService(
                store: CommittingStore(current: current, proposal: proposed, committed: committed),
                workdayProvider: EvidenceTestWorkday(value: workday)
            )
            let returned = try service.save(blocks: [block()], for: day, expectedRevision: 1, within: workday)
            #expect(returned == committed)
            #expect(returned != proposed)
        }
    }

    private var legacyJSON: String {
        #"{"date":{"year":2026,"month":10,"day":12},"revision":1,"blocks":[{"id":"00000000-0000-0000-0000-000000000001","kind":"focus","startMinute":540,"endMinute":600,"note":"Plan"}]}"#
    }

    private func planData(evidenceJSON: String) -> Data {
        Data((String(legacyJSON.dropLast()) + ",\"resolutionEvidence\":\(evidenceJSON)}").utf8)
    }

    private func block() -> SelectedDayPlanBlock {
        SelectedDayPlanBlock(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, kind: .focus,
            startMinute: 540, endMinute: 600, note: "Plan"
        )
    }

    private func documentData(_ plan: SelectedDayPlan) throws -> Data {
        struct Document: Encodable { let schemaVersion = 2; let plan: SelectedDayPlan }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Document(plan: plan))
    }

    private struct FileFixture {
        let parent: URL
        let store: FileSelectedDayPlanStore
        let primary: URL
        let backup: URL

        init(day: SelectedDayPlanDate) throws {
            parent = FileManager.default.temporaryDirectory.appending(
                path: "gentle-loop-resolution-evidence-\(UUID().uuidString)", directoryHint: .isDirectory
            )
            let root = parent.appending(path: "plans", directoryHint: .isDirectory)
            store = FileSelectedDayPlanStore(rootURL: root)
            primary = root.appending(path: "selected-day-\(day.storageKey).json")
            backup = root.appending(path: "selected-day-\(day.storageKey).backup.json")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: parent) }
    }

    private struct CommittingStore: SelectedDayPlanStoring {
        let current: SelectedDayPlan
        let proposal: SelectedDayPlan
        let committed: SelectedDayPlan

        func load(for date: SelectedDayPlanDate) throws -> SelectedDayPlan? { current }

        @discardableResult
        func replace(
            _ plan: SelectedDayPlan, expectedRevision: Int,
            validating validate: @escaping @Sendable (SelectedDayPlan) throws -> Void
        ) throws -> SelectedDayPlan {
            #expect(plan == proposal)
            #expect(expectedRevision == current.revision)
            try validate(current)
            return committed
        }
    }

    private struct EvidenceTestWorkday: SelectedDayPlanWorkdayProviding {
        let value: SelectedDayPlanWorkday
        func workday(for date: SelectedDayPlanDate) throws -> SelectedDayPlanWorkday { value }
    }
}
