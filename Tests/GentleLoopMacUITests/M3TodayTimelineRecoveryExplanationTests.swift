#if DEBUG
import Foundation
import Testing

@testable import GentleLoopMacUI

@Suite("M3-A21 typed recovery explanations")
struct M3TodayTimelineRecoveryExplanationTests {
    @Test("Native recovery payloads preserve clean exit, logout and known shutdown causes")
    func knownUnavailableCauses() throws {
        let fixture = try RecoveryExplanationFixture()
        let cases: [(A17EvidenceReason, String)] = [
            (.cleanExit, "recorded clean app exit"),
            (.logout, "recorded logout"),
            (.knownShutdown, "recorded system shutdown")
        ]
        for (reason, cause) in cases {
            let bytes = try fixture.payload(classification: .unavailable, reason: reason)
            let segment = try fixture.project(.unavailable, code: "a17.lifecycle.unavailable", evidence: bytes)
            #expect(segment.explanation.contains(cause))
            #expect(segment.kind == .unavailable)
            guard case let .actual(record) = segment.source else {
                Issue.record("Recovery explanation must preserve the original Actual record")
                return
            }
            #expect(record.evidencePayload == bytes)
            #expect(record.reasonCode == "a17.lifecycle.unavailable")
        }
    }

    @Test("Native uncertainty causes stay distinct without inferring a crash or clean exit")
    func supportedUnknownCauses() throws {
        let fixture = try RecoveryExplanationFixture()
        let cases: [(A17EvidenceReason, String)] = [
            (.processReopenedWithoutCleanMarker, "reopened without a clean exit marker"),
            (.missingMarker, "lifecycle marker was missing"),
            (.malformedMarker, "lifecycle marker could not be read")
        ]
        for (reason, cause) in cases {
            let bytes = try fixture.payload(classification: .unknown, reason: reason)
            let segment = try fixture.project(.unknown, code: "a17.lifecycle.unknown", evidence: bytes)
            #expect(segment.explanation.contains(cause))
            #expect(segment.explanation.contains("could not be established"))
            #expect(!segment.explanation.localizedCaseInsensitiveContains("crash"))
            #expect(!segment.explanation.contains("after a recorded clean app exit"))
            #expect(segment.kind == .unknown)
        }
    }

    @Test("Recognized recovery evidence requires the supported version")
    func unsupportedVersionsFail() throws {
        let fixture = try RecoveryExplanationFixture()
        for version in [0, 2] {
            let bytes = try fixture.payload(version: version, classification: .unavailable, reason: .cleanExit)
            #expect(throws: M3TodayTimelineError.invalidEvidence) {
                try fixture.project(.unavailable, code: "a17.lifecycle.unavailable", evidence: bytes)
            }
        }
    }

    @Test("Actual kind, reason code, payload classification and cause must agree")
    func inconsistentRecoveryEvidenceFails() throws {
        let fixture = try RecoveryExplanationFixture()
        let cases: [(M3ActualKind, String, A17EvidenceClass, A17EvidenceReason)] = [
            (.unknown, "a17.lifecycle.unavailable", .unavailable, .cleanExit),
            (.focus, "a17.lifecycle.unavailable", .unavailable, .cleanExit),
            (.unavailable, "a17.lifecycle.unavailable", .unknown, .missingMarker),
            (.unknown, "a17.lifecycle.unknown", .unavailable, .cleanExit),
            (.unavailable, "a17.lifecycle.unavailable", .unavailable, .missingMarker),
            (.unknown, "a17.lifecycle.unknown", .unknown, .cleanExit)
        ]
        for (kind, code, classification, reason) in cases {
            let bytes = try fixture.payload(classification: classification, reason: reason)
            #expect(throws: M3TodayTimelineError.invalidEvidence) {
                try fixture.project(kind, code: code, evidence: bytes)
            }
        }
    }

    @Test("Unbounded checkpoint or time failures cannot become recovery segment proof")
    func nonmaterializableReasonsFail() throws {
        let fixture = try RecoveryExplanationFixture()
        let cases: [(A17EvidenceClass, A17EvidenceReason)] = [
            (.unknown, .incoherentMarker),
            (.unavailable, .missingCheckpoint), (.unavailable, .invalidCheckpoint),
            (.unavailable, .checkpointAfterNow), (.unavailable, .checkpointNotBeforeNow),
            (.unavailable, .checkpointDoesNotBoundCleanBoundary),
            (.unavailable, .invalidCleanBoundary), (.unavailable, .invalidCurrentTime)
        ]
        for (classification, reason) in cases {
            let bytes = try fixture.payload(classification: classification, reason: reason)
            let kind: M3ActualKind = classification == .unknown ? .unknown : .unavailable
            let code = classification == .unknown ? "a17.lifecycle.unknown" : "a17.lifecycle.unavailable"
            #expect(throws: M3TodayTimelineError.invalidEvidence) {
                try fixture.project(kind, code: code, evidence: bytes)
            }
        }
    }

    @Test("Native recovery segment evidence requires closure while generic open records stay limited")
    func nativeRecoverySegmentsMustBeClosed() throws {
        let fixture = try RecoveryExplanationFixture()
        let cases: [(M3ActualKind, A17EvidenceClass, A17EvidenceReason, String)] = [
            (.unavailable, .unavailable, .cleanExit, "a17.lifecycle.unavailable"),
            (.unknown, .unknown, .missingMarker, "a17.lifecycle.unknown")
        ]
        for (kind, classification, reason, code) in cases {
            let bytes = try fixture.payload(classification: classification, reason: reason)
            #expect(throws: M3TodayTimelineError.invalidEvidence) {
                try fixture.project(kind, code: code, evidence: bytes, closed: false)
            }
            let generic = try fixture.project(kind, code: "legacy.recovery", evidence: nil, closed: false)
            #expect(generic.sourceEnd == nil)
            #expect(generic.explanation.contains("No supported recovery cause is available"))
        }
    }

    @Test("Missing, malformed and unsupported recognized wire shapes fail explicitly")
    func missingOrMalformedRecoveryEvidenceFails() throws {
        let fixture = try RecoveryExplanationFixture()
        let stringEnums = Data(#"{"version":1,"checkpointID":"11111111-1111-1111-1111-111111111111","classification":"unavailable","reason":"cleanExit"}"#.utf8)
        let missingCheckpoint = Data(#"{"version":1,"classification":{"unavailable":{}},"reason":{"cleanExit":{}}}"#.utf8)
        let unsupportedCause = Data(#"{"version":1,"checkpointID":"11111111-1111-1111-1111-111111111111","classification":{"unavailable":{}},"reason":{"guessedCrash":{}}}"#.utf8)
        let invalid: [Data?] = [nil, Data("not-json".utf8), stringEnums, missingCheckpoint, unsupportedCause]
        for evidence in invalid {
            for (kind, code) in [(M3ActualKind.unavailable, "a17.lifecycle.unavailable"),
                                 (.unknown, "a17.lifecycle.unknown")] {
                #expect(throws: M3TodayTimelineError.invalidEvidence) {
                    try fixture.project(kind, code: code, evidence: evidence)
                }
            }
        }
    }

    @Test("Unrecognized recovery records qualify their cause instead of claiming verified evidence")
    func unsupportedRecordsHaveLimitedExplanations() throws {
        let fixture = try RecoveryExplanationFixture()
        let nativeBytes = try fixture.payload(classification: .unavailable, reason: .cleanExit)
        for evidence in [nil, Data("opaque-evidence".utf8), nativeBytes] as [Data?] {
            for kind in [M3ActualKind.unavailable, .unknown] {
                let segment = try fixture.project(kind, code: "legacy.recovery", evidence: evidence)
                #expect(segment.kind == kind)
                #expect(segment.explanation.contains("No supported recovery cause is available"))
                #expect(!segment.explanation.contains("according to recorded lifecycle evidence"))
                #expect(!segment.explanation.contains("recorded clean app exit"))
                #expect(!segment.explanation.localizedCaseInsensitiveContains("crash"))
            }
        }
    }
}

private struct RecoveryExplanationFixture {
    let day: M3TodayTimelineDay
    let workday: M3WorkdaySnapshot

    init() throws {
        let civil = try M3TodayTimelineDay(dateKey: "2026-10-02", timeZoneIdentifier: "America/Vancouver",
                                           workday: nil)
        workday = M3WorkdaySnapshot(ruleID: UUID(), ruleRevision: 8, localDayKey: civil.dateKey,
            startsAt: civil.start.addingTimeInterval(9 * 3600), endsAt: civil.start.addingTimeInterval(18 * 3600),
            timeZoneIdentifier: civil.timeZoneIdentifier)
        day = try M3TodayTimelineDay(dateKey: civil.dateKey, timeZoneIdentifier: civil.timeZoneIdentifier,
                                     workday: workday)
    }

    /// Encode the actual producer type, so mirror compatibility is exercised
    /// against the native enum-object wire shape rather than another test mirror.
    func payload(version: Int = 1, classification: A17EvidenceClass, reason: A17EvidenceReason) throws -> Data {
        try JSONEncoder().encode(A17RecoverySegmentEvidence(version: version, checkpointID: UUID(),
                                                            classification: classification, reason: reason))
    }

    func project(_ kind: M3ActualKind, code: String, evidence: Data?, closed: Bool = true) throws -> M3TodayTimelineSegment {
        let end = workday.startsAt.addingTimeInterval(60)
        let actual = M3ActualInterval(executionID: UUID(), kind: kind, startedAt: workday.startsAt,
            endedAt: closed ? end : nil, plannedOccurrenceID: nil, reasonCode: code, evidencePayload: evidence,
            workdaySnapshot: workday)
        let snapshot = M3DataSnapshot(plannedOccurrences: [], actualIntervals: [actual], runtime: nil, quarantine: [])
        let projection = try M3TodayTimelineProjector.project(snapshot: snapshot, day: day, observedAt: end)
        return try #require(projection.completedActual.first ?? projection.presentation(at: end).openSegment)
    }
}
#endif
