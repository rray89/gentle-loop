import CoreData
import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

/// These tests never construct an App, window, Lab session, or live scheduler.
@Suite("Native recovery readiness", .serialized)
struct M3NativeRecoveryReadinessTests {
    @Test("pristine observation is attachment-bound and read-only across reopen")
    func pristineObserveAndReopen() throws {
        let f = try RecoveryReaderFixture(); defer { f.remove() }
        let before = try f.repository.loadSnapshot(), files = try f.authorityBytes()
        let oldReader = M3NativeRecoveryReader(repository: f.repository)
        guard case let .sessionInitializationRequired(first) = oldReader.observe(at: reading()) else {
            Issue.record("Pristine input did not require initialization"); return
        }
        #expect(first.scope == .unmanaged)
        #expect(first.storeURL == f.repository.storeURL)
        #expect(first.attachment == ObjectIdentifier(f.repository))
        #expect(first.snapshot == before)
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try f.authorityBytes() == files)
        try f.reopen()
        guard case let .sessionInitializationRequired(second) = M3NativeRecoveryReader(repository: f.repository).observe(at: reading()) else {
            Issue.record("Reopened input did not require initialization"); return
        }
        #expect(second.snapshot == before)
        #expect(second.storeURL == first.storeURL)
        #expect(second.attachment != first.attachment)
        #expect(second.scope == .unmanaged)
        expectBlocked(oldReader.observe(at: reading()), .repositoryUnavailable)
    }

    @Test("managed samples retain the admitted root stamp and retire with its generation")
    func managedIdentityAndRetirement() throws {
        let parent = URL(fileURLWithPath: "/private/tmp/gl-recovery-managed-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: parent) }
        let root = parent.appending(path: "managed")
        let admission = try #require(try StorageRootAdmission.join(at: root, role: .application))
        defer { try? admission.close() }
        let repository = try M3DataBootstrap.open(dataRootURL: root, now: now,
            fallbackTimeZone: zone, makeID: UUID.init, admission: admission).repository
        try repository.install(nativeSnapshot())
        let reader = M3NativeRecoveryReader(repository: repository)
        guard case let .sessionInitializationRequired(sample) = reader.observe(at: reading()) else {
            Issue.record("Managed pristine input did not require initialization"); return
        }
        #expect(sample.scope == .managed(admission.stamp))
        #expect(sample.attachment == ObjectIdentifier(repository))
        let next = try repository.validateManagedRootProtocol(detaching: false)
        defer { try? next.shutdown(); try? next.rootAdmission?.close() }
        expectBlocked(reader.observe(at: reading()), .repositoryUnavailable)
        guard case let .sessionInitializationRequired(nextSample) = M3NativeRecoveryReader(repository: next).observe(at: reading()) else {
            Issue.record("New generation could not sample pristine authority"); return
        }
        #expect(nextSample.snapshot == sample.snapshot)
        #expect(nextSample.attachment != sample.attachment)
        #expect(nextSample.scope == .managed(try #require(next.rootAdmission?.stamp)))
        #expect(nextSample.scope != sample.scope)
    }

    @Test("valid compatibility session and onboarding require a transition without erasure", arguments: [false, true])
    func compatibilityPreserved(onboardingOnly: Bool) throws {
        let configuration = try makeConfiguration()
        let session = SessionSnapshot(state: .init(activeIntent: nil, automation: .running,
            completedIntents: [], routineCompletedFocusCount: 0, commandResultsByID: [:]),
            lastDurableObservation: reading(), greatestTrustedWallTime: now,
            processLifecycle: .running, timeZoneIdentifier: zone.identifier)
        let progress = OnboardingProgress.completed(configuration: configuration, launchAtLoginEnabled: false)
        let snapshot = try nativeSnapshot(session: onboardingOnly ? nil : JSONEncoder().encode(session),
            onboarding: JSONEncoder().encode(progress))
        let f = try RecoveryReaderFixture(snapshot: snapshot); defer { f.remove() }
        let before = try f.repository.loadSnapshot(), files = try f.authorityBytes()
        expectBlocked(M3NativeRecoveryReader(repository: f.repository).observe(at: reading()), .modeTransitionRequired)
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try f.authorityBytes() == files)
        try f.reopen()
        expectBlocked(M3NativeRecoveryReader(repository: f.repository).observe(at: reading()), .modeTransitionRequired)
        #expect(try f.repository.loadSnapshot() == before)
    }

    @Test("empty and malformed compatibility bytes remain in their private repository", arguments: [0, 1, 2, 3])
    func corruptCompatibilityPreserved(kind: Int) throws {
        let f = try RecoveryReaderFixture(); defer { f.remove() }
        let field = kind < 2 ? "session" : "onboarding"
        let corrupt = kind % 2 == 0 ? Data() : Data([0x7b, 0x00, 0xff, 0x7d])
        let context = try #require(Mirror(reflecting: f.repository).children.first { $0.label == "context" }?.value as? NSManagedObjectContext)
        // Private test-only corruption. No production hook is added or promoted.
        try f.repository.withHistoryAccess { _ in
            let row = try #require(context.fetch(NSFetchRequest<NSManagedObject>(entityName: "M3RuntimeState")).first)
            row.setValue(corrupt, forKey: field); try context.save()
        }
        let before = try f.repository.loadSnapshot(), files = try f.authorityBytes()
        let result = M3NativeRecoveryReader(repository: f.repository).observe(at: reading())
        expectBlocked(result, .malformedCompatibilityPayload)
        if case let .blocked(block) = result { #expect(block.sample?.snapshot == before) }
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try f.authorityBytes() == files)
        let url = f.repository.storeURL
        try f.repository.shutdown()
        let closedBytes = try f.authorityBytes()
        #expect(throws: M3DataRepositoryError.invalidTypedPayload) {
            _ = try CoreDataM3DataRepository.open(storeURL: url)
        }
        #expect(try f.authorityBytes() == closedBytes)
    }

    @Test("a committed native receipt and no-open history never establish normal readiness")
    func nativeHistoryAndOldReceipt() throws {
        let f = try RecoveryReaderFixture(); defer { f.remove() }
        let owner = M3DayBoundaryOperationOwner()
        let first = try owner.advance(repository: f.repository, at: reading(), globalPolicy: .automatic,
            topology: .asymmetric, retryDelay: .oneMinute)
        try #require(first != nil)
        let end = try SelectedDayPlanTime.instant(on: day, minute: 17 * 60, in: zone)
        _ = try owner.advance(repository: f.repository, at: reading(at: end), globalPolicy: .automatic,
            topology: .asymmetric, retryDelay: .oneMinute)
        let before = try f.repository.loadSnapshot(), files = try f.authorityBytes()
        #expect(before.runtime?.activeExecutionID == nil)
        #expect(!before.actualIntervals.isEmpty)
        #expect(!before.actionReceipts.isEmpty)
        expectBlocked(M3NativeRecoveryReader(repository: f.repository).observe(at: reading(at: end.addingTimeInterval(60))), .missingProductionCheckpoint)
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try f.authorityBytes() == files)
        try f.reopen()
        expectBlocked(M3NativeRecoveryReader(repository: f.repository).observe(at: reading(at: end.addingTimeInterval(60))), .missingProductionCheckpoint)
        #expect(try f.repository.loadSnapshot() == before)
        let session = SessionSnapshot(state: .init(activeIntent: nil, automation: .running,
            completedIntents: [], routineCompletedFocusCount: 0, commandResultsByID: [:]),
            lastDurableObservation: reading(at: end), greatestTrustedWallTime: end,
            processLifecycle: .running, timeZoneIdentifier: zone.identifier)
        let context = try #require(Mirror(reflecting: f.repository).children.first { $0.label == "context" }?.value as? NSManagedObjectContext)
        let sessionBytes = try JSONEncoder().encode(session)
        try f.repository.withHistoryAccess { _ in
            let row = try #require(context.fetch(NSFetchRequest<NSManagedObject>(entityName: "M3RuntimeState")).first)
            row.setValue(sessionBytes, forKey: "session"); try context.save()
        }
        let coexistence = try f.repository.loadSnapshot(), coexistenceBytes = try f.authorityBytes()
        expectBlocked(M3NativeRecoveryReader(repository: f.repository).observe(at: reading(at: end.addingTimeInterval(60))), .modeTransitionRequired)
        #expect(coexistence.actualIntervals == before.actualIntervals)
        #expect(coexistence.actionReceipts == before.actionReceipts)
        #expect(try f.repository.loadSnapshot() == coexistence)
        #expect(try f.authorityBytes() == coexistenceBytes)
        try f.reopen()
        #expect(try f.repository.loadSnapshot() == coexistence)
    }

    @Test("raw values have only advisory initialization and cannot mint repository identity")
    func rawSnapshotAdvice() throws {
        #expect(M3NativeRecoveryReader.advice(for: try nativeSnapshot(), at: reading()) == .sessionInitializationRequired)
        let revision = try nativeSnapshot(revision: 1)
        #expect(M3NativeRecoveryReader.advice(for: revision, at: reading()) == .blocked(.missingProductionCheckpoint))
    }

    @Test("only supported canonical names can initialize native input",
          arguments: ["America/Vancouver", "America/New_York", "GMT+0600", "GMT-0800"])
    func supportedNamedAnchors(identifier: String) throws {
        let configuration = try makeConfiguration(anchor: identifier)
        // Preserve the existing permissive configuration/legacy codec contract.
        try configuration.validate()
        let snapshot = try nativeSnapshot(configuration: JSONEncoder().encode(configuration))
        let f = try RecoveryReaderFixture(snapshot: snapshot); defer { f.remove() }
        let before = try f.repository.loadSnapshot(), files = try f.authorityBytes()
        let advice = M3NativeRecoveryReader.advice(for: snapshot, at: reading())
        let observation = M3NativeRecoveryReader(repository: f.repository).observe(at: reading())
        if ["America/Vancouver", "America/New_York"].contains(identifier) {
            #expect(advice == .sessionInitializationRequired)
            guard case let .sessionInitializationRequired(sample) = observation else {
                Issue.record("Supported named anchor did not require initialization"); return
            }
            #expect(sample.snapshot == before)
        } else {
            #expect(advice == .blocked(.missingNamedAnchor))
            expectBlocked(observation, .missingNamedAnchor)
            if case let .blocked(block) = observation { #expect(block.sample?.snapshot == before) }
        }
        #expect(try f.repository.loadSnapshot() == before)
        #expect(try f.authorityBytes() == files)
    }

    @Test("historical names use the same supported policy without changing Lab codecs",
          arguments: ["America/Vancouver", "America/New_York", "GMT+0600", "GMT-0800"])
    func historicalNamedZones(identifier: String) throws {
        let event = try checkpointEvent(history: [historicalDay(timeZone: identifier)])
        let checkpoint = try JSONDecoder().decode(A17LastValidCheckpoint.self, from: #require(event.payload))
        #expect(checkpoint.isUsable()) // The shared historical/Debug codec is unchanged.
        let snapshot = replacing(try nativeSnapshot(revision: 1), events: [try markerEvent(), event])
        let advice = M3NativeRecoveryReader.advice(for: snapshot, at: reading())
        let expected: M3NativeRecoveryBlock.Reason = ["America/Vancouver", "America/New_York"].contains(identifier)
            ? .unprovedProvenance : .invalidHistoricalCoverage
        #expect(blockReason(advice) == expected)
        if case let .blocked(_, assessment) = advice { #expect(assessment?.boundedGap != nil) }
    }

    @Test("invalid clocks block before sampling", arguments: [0, 1, 2])
    func invalidClocks(kind: Int) throws {
        let f = try RecoveryReaderFixture(); defer { f.remove() }
        let clock = kind == 0 ? reading(at: Date(timeIntervalSinceReferenceDate: .infinity))
            : reading(seconds: kind == 1 ? -1 : .infinity)
        let files = try f.authorityBytes()
        let result = M3NativeRecoveryReader(repository: f.repository).observe(at: clock)
        expectBlocked(result, .invalidClock)
        if case let .blocked(block) = result { #expect(block.sample == nil) }
        #expect(try f.authorityBytes() == files)
    }

    @Test("invalid runtime, configuration, anchor and future authority fail closed", arguments: [0, 1, 2, 3, 4, 5, 6])
    func invalidNativeInputs(kind: Int) throws {
        var snapshot = try nativeSnapshot()
        let reason: M3NativeRecoveryBlock.Reason
        switch kind {
        case 0: snapshot = try nativeSnapshot(revision: -1); reason = .invalidRuntime
        case 1: snapshot = try nativeSnapshot(revision: Int.max); reason = .invalidRuntime
        case 2: snapshot = try nativeSnapshot(configuration: Data("{".utf8)); reason = .invalidConfiguration
        case 3: snapshot = try nativeSnapshot(configuration: JSONEncoder().encode(makeConfiguration(anchor: nil))); reason = .missingNamedAnchor
        case 4: snapshot = replacing(snapshot, identities: []); reason = .invalidRuntime
        case 5: snapshot = replacing(snapshot, identities: [.init(deviceID: deviceID, createdAt: now.addingTimeInterval(1))]); reason = .invalidRuntime
        default:
            snapshot = replacing(snapshot, events: [.init(eventID: UUID(), idempotencyKey: UUID(),
                occurredAt: now.addingTimeInterval(1), kind: "unrecognized", payload: nil)])
            reason = .clockBeforeEvidence
        }
        #expect(blockReason(M3NativeRecoveryReader.advice(for: snapshot, at: reading())) == reason)
    }

    @Test("outer corruption, unsupported version, duplicate identity/revision and corrupt tail are not skipped", arguments: [0, 1, 2, 3, 4, 5, 6])
    func strictJournal(kind: Int) throws {
        var events = try journal()
        let reason: M3NativeRecoveryBlock.Reason
        switch kind {
        case 0:
            events.append(.init(eventID: id(50), idempotencyKey: id(50), occurredAt: now, kind: A17LifecycleEventKind.marker, payload: Data("{".utf8)))
            reason = .malformedJournal
        case 1:
            events[0] = try markerEvent(version: 2); reason = .malformedJournal
        case 2:
            events.append(events[0]); reason = .malformedJournal
        case 3:
            events.append(try markerEvent(eventID: id(51))); reason = .incoherentJournal
        case 4:
            events[0] = try markerEvent(revision: 3); reason = .incoherentJournal
        case 5:
            events.append(.init(eventID: id(52), idempotencyKey: id(52), occurredAt: now, kind: "a17.lifecycle.checkpoint.v2", payload: nil))
            reason = .unsupportedJournal
        default:
            events[1] = try checkpointEvent(version: 2); reason = .malformedJournal
        }
        let snapshot = replacing(try nativeSnapshot(revision: 2), events: events)
        #expect(blockReason(M3NativeRecoveryReader.advice(for: snapshot, at: reading())) == reason)
    }

    @Test("all inner markers remain strict, including an older corrupt record", arguments: [0, 1, 2, 3])
    func innerMarkers(kind: Int) throws {
        let bytes: Data
        let reason: M3NativeRecoveryBlock.Reason
        switch kind {
        case 0, 3: bytes = Data([0x7b, 0xff, 0x00, 0x7d]); reason = .malformedMarker
        case 1: bytes = try JSONEncoder().encode(A17LifecycleMarker(version: 2, sessionID: sessionID, state: .running, changedAt: checkpointAt)); reason = .unsupportedJournal
        default: bytes = try JSONEncoder().encode(A17LifecycleMarker(sessionID: id(99), state: .cleanExit, changedAt: checkpointAt)); reason = .incoherentJournal
        }
        var events = [try markerEvent(bytes: bytes), try checkpointEvent()]
        if kind == 3 { events.append(try markerEvent(eventID: id(60), revision: 2)) }
        let snapshot = replacing(try nativeSnapshot(revision: 2), events: events)
        let advice = M3NativeRecoveryReader.advice(for: snapshot, at: reading())
        #expect(blockReason(advice) == reason)
        if kind == 0, case let .blocked(_, assessment) = advice { #expect(assessment?.markerBytesToPreserve == bytes) }
        #expect(snapshot.actionEvents.first?.payload == events.first?.payload)
    }

    @Test("future/equal boundaries, missing or invalid coverage and missing checkpoint block", arguments: [0, 1, 2, 3, 4])
    func temporalCoverage(kind: Int) throws {
        var events = try journal()
        let reason: M3NativeRecoveryBlock.Reason
        switch kind {
        case 0:
            events = [try markerEvent(at: now), try checkpointEvent(at: now)]; reason = .unusableTemporalBoundary
        case 1:
            events = [try markerEvent(at: now.addingTimeInterval(1)), try checkpointEvent(at: now.addingTimeInterval(1))]; reason = .clockBeforeEvidence
        case 2:
            events[1] = try checkpointEvent(history: []); reason = .missingHistoricalCoverage
        case 3:
            events[1] = try checkpointEvent(history: [try historicalDay(timeZone: "Unrecognized/Zone")]); reason = .invalidHistoricalCoverage
        default: events.removeLast(); reason = .missingProductionCheckpoint
        }
        #expect(blockReason(M3NativeRecoveryReader.advice(for: replacing(try nativeSnapshot(revision: 1), events: events), at: reading())) == reason)
    }

    @Test("running, clean, missing marker and Lab evidence never permit ordinary execution", arguments: [0, 1, 2, 3])
    func provenanceAlwaysBlocks(kind: Int) throws {
        var events = try journal(state: kind == 1 ? .cleanExit : .running)
        if kind == 2 { events.removeFirst() }
        if kind == 3 {
            // Release recognizes and refuses the tag; it does not promote a Lab codec.
            events.append(.init(eventID: id(70), idempotencyKey: id(70), occurredAt: checkpointAt,
                kind: "a17.lifecycle.lab-origin.v1", payload: Data("{}".utf8)))
        }
        let advice = M3NativeRecoveryReader.advice(for: replacing(try nativeSnapshot(revision: 1), events: events), at: reading())
        #expect(blockReason(advice) == (kind == 3 ? .labEvidence : .unprovedProvenance))
        if case let .blocked(_, assessment) = advice { #expect(assessment?.boundedGap != nil) }
    }

    @Test("unknown receipt and malformed known receipt cannot be skipped", arguments: [false, true])
    func strictReceipts(known: Bool) throws {
        let request = known ? Data("{\"format\":\"m3-rest-extension\",\"version\":1}".utf8) : Data("{\"format\":\"unrecognized\"}".utf8)
        let receipt = M3ActionReceipt(operationID: UUID(), requestData: request, resultData: Data("{}".utf8))
        let snapshot = replacing(try nativeSnapshot(), receipts: [receipt])
        #expect(blockReason(M3NativeRecoveryReader.advice(for: snapshot, at: reading())) == (known ? .invalidReceipt : .unsupportedReceipt))
    }

    @Test("extracted codecs preserve the established sorted-key wire bytes")
    func goldenCodecs() throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let at = Date(timeIntervalSinceReferenceDate: 60)
        let marker = A17LifecycleMarker(sessionID: sessionID, state: .running, changedAt: at)
        #expect(String(decoding: try encoder.encode(marker), as: UTF8.self) == "{\"changedAt\":60,\"sessionID\":\"00000000-0000-0000-0000-000000000001\",\"state\":\"running\",\"version\":1}")
        let checkpoint = A17LastValidCheckpoint(id: id(10), sessionID: sessionID, storeRevision: 7, at: at,
            openExecutionID: nil, openKind: nil, historicalDays: [])
        #expect(String(decoding: try encoder.encode(checkpoint), as: UTF8.self) == "{\"at\":60,\"historicalDays\":[],\"id\":\"00000000-0000-0000-0000-000000000010\",\"sessionID\":\"00000000-0000-0000-0000-000000000001\",\"storeRevision\":7,\"version\":1,\"workdaySnapshotIDs\":[]}")
        let envelope = A17LifecycleMarkerEnvelope(storeRevision: 7, markerBytes: Data([0x7b, 0x00, 0x7d]))
        #expect(String(decoding: try encoder.encode(envelope), as: UTF8.self) == "{\"markerBytes\":\"ewB9\",\"storeRevision\":7,\"version\":1}")
        #expect(try JSONDecoder().decode(A17LastValidCheckpoint.self, from: encoder.encode(checkpoint)) == checkpoint)
        for state in [A17LifecycleMarker.State.running, .cleanExit, .logout, .knownShutdown] {
            let value = A17LifecycleMarker(sessionID: sessionID, state: state, changedAt: at)
            let expected = "{\"changedAt\":60,\"sessionID\":\"00000000-0000-0000-0000-000000000001\",\"state\":\"\(state.rawValue)\",\"version\":1}"
            #expect(String(decoding: try encoder.encode(value), as: UTF8.self) == expected)
            #expect(try JSONDecoder().decode(A17LifecycleMarker.self, from: encoder.encode(value)) == value)
        }
        let workday = M3WorkdaySnapshot(ruleID: id(21), ruleRevision: 0, localDayKey: "2001-01-01",
            startsAt: .init(timeIntervalSinceReferenceDate: 0), endsAt: .init(timeIntervalSinceReferenceDate: 3600), timeZoneIdentifier: "UTC")
        let occurrence = M3PlannedOccurrence(occurrenceID: id(30), dateKey: "2001-01-01", planRevision: 1,
            kind: .focus, startsAt: .init(timeIntervalSinceReferenceDate: 0), endsAt: .init(timeIntervalSinceReferenceDate: 1800), anchorTimeZoneIdentifier: "UTC")
        let history = A17HistoricalDaySnapshot(id: id(20), workday: workday, plannedOccurrences: [occurrence])
        let expectedHistory = #"{"id":"00000000-0000-0000-0000-000000000020","plannedOccurrences":[{"anchorTimeZoneIdentifier":"UTC","dateKey":"2001-01-01","endsAt":1800,"kind":"focus","occurrenceID":"00000000-0000-0000-0000-000000000030","planRevision":1,"startsAt":0}],"workday":{"endsAt":3600,"localDayKey":"2001-01-01","ruleID":"00000000-0000-0000-0000-000000000021","ruleRevision":0,"startsAt":0,"timeZoneIdentifier":"UTC"}}"#
        #expect(String(decoding: try encoder.encode(history), as: UTF8.self) == expectedHistory)
        #expect(try JSONDecoder().decode(A17HistoricalDaySnapshot.self, from: encoder.encode(history)) == history)
        let populated = A17LastValidCheckpoint(id: id(10), sessionID: sessionID, storeRevision: 7, at: at,
            openExecutionID: id(31), openKind: .focus, historicalDays: [history])
        #expect(try JSONDecoder().decode(A17LastValidCheckpoint.self, from: encoder.encode(populated)) == populated)
        #expect(populated.isUsable())
    }

    #if DEBUG
    @Test("the synthetic writer journal still requires its Debug-only Lab origin")
    func labGuardUnchanged() throws {
        #expect(throws: (any Error).self) { try A17LifecycleJournal.validate(events: journal(), runtimeRevision: 1) }
    }
    #endif

    private func blockReason(_ advice: M3NativeRecoveryAdvice) -> M3NativeRecoveryBlock.Reason? {
        if case let .blocked(reason, _) = advice { return reason }; return nil
    }
    private func expectBlocked(_ result: M3NativeRecoveryReadiness, _ reason: M3NativeRecoveryBlock.Reason) {
        guard case let .blocked(block) = result else { Issue.record("Expected blocked: \(reason)"); return }
        #expect(block.reason == reason)
    }
}

private let zone = TimeZone(identifier: "America/Vancouver")!
private let day = SelectedDayPlanDate(year: 2027, month: 2, day: 11)
private let now = try! SelectedDayPlanTime.instant(on: day, minute: 10 * 60, in: zone)
private let checkpointAt = now.addingTimeInterval(-60)
private let sessionID = id(1)
private let deviceID = id(2)
private func id(_ value: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", value))! }
private func reading(at: Date = now, seconds: TimeInterval = 1) -> ClockReading {
    .init(wallTime: at, continuousTime: .init(scopeID: id(3), seconds: seconds))
}
private func makeConfiguration(anchor: String? = zone.identifier) throws -> GentleLoopConfiguration {
    let rules = Weekday.allCases.map { WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: true,
        localStartTime: .init(hour: 9, minute: 0), localEndTime: .init(hour: 17, minute: 0)) }
    return .init(workdayRules: rules, routineCadence: .recommended, scheduleRules: [],
        workdayCalendar: anchor.map { .init(anchorTimeZoneIdentifier: $0, baselineRules: rules) })
}
private func nativeSnapshot(configuration: Data? = nil, revision: Int = 0, session: Data? = nil,
                            onboarding: Data? = nil) throws -> M3DataSnapshot {
    .init(plannedOccurrences: [], actualIntervals: [], runtime: .init(deviceID: deviceID,
        configuration: try configuration ?? JSONEncoder().encode(makeConfiguration()), session: session,
        onboarding: onboarding, activeExecutionID: nil, sessionRevision: revision), quarantine: [],
        deviceIdentities: [.init(deviceID: deviceID, createdAt: now.addingTimeInterval(-3600))])
}
private func replacing(_ snapshot: M3DataSnapshot, events: [M3ActionEvent]? = nil,
                       receipts: [M3ActionReceipt]? = nil, identities: [M3DeviceIdentity]? = nil) -> M3DataSnapshot {
    .init(plannedOccurrences: snapshot.plannedOccurrences, actualIntervals: snapshot.actualIntervals,
        runtime: snapshot.runtime, quarantine: snapshot.quarantine, planDocuments: snapshot.planDocuments,
        reminderDocuments: snapshot.reminderDocuments, actionReceipts: receipts ?? snapshot.actionReceipts,
        lifecycleIntervals: snapshot.lifecycleIntervals, actionEvents: events ?? snapshot.actionEvents,
        deviceIdentities: identities ?? snapshot.deviceIdentities, retentionState: snapshot.retentionState,
        planProposals: snapshot.planProposals)
}
private func historicalDay(timeZone: String = zone.identifier) throws -> A17HistoricalDaySnapshot {
    .init(id: id(20), workday: .init(ruleID: id(21), ruleRevision: 0, localDayKey: day.storageKey,
        startsAt: try SelectedDayPlanTime.instant(on: day, minute: 9 * 60, in: zone),
        endsAt: try SelectedDayPlanTime.instant(on: day, minute: 17 * 60, in: zone),
        timeZoneIdentifier: timeZone), plannedOccurrences: [])
}
private func checkpointEvent(version: Int = 1, at: Date = checkpointAt,
                             history: [A17HistoricalDaySnapshot]? = nil) throws -> M3ActionEvent {
    let value = A17LastValidCheckpoint(version: version, id: id(10), sessionID: sessionID, storeRevision: 1,
        at: at, openExecutionID: nil, openKind: nil, historicalDays: try history ?? [historicalDay()])
    return .init(eventID: value.id, idempotencyKey: value.id, occurredAt: at,
        kind: A17LifecycleEventKind.checkpoint, payload: try JSONEncoder().encode(value))
}
private func markerEvent(eventID: UUID = id(11), version: Int = 1, revision: Int = 1,
                         at: Date = checkpointAt, bytes: Data? = nil,
                         state: A17LifecycleMarker.State = .running) throws -> M3ActionEvent {
    let marker = try bytes ?? JSONEncoder().encode(A17LifecycleMarker(sessionID: sessionID, state: state, changedAt: at))
    let envelope = A17LifecycleMarkerEnvelope(version: version, storeRevision: revision, markerBytes: marker)
    return .init(eventID: eventID, idempotencyKey: eventID, occurredAt: at,
        kind: A17LifecycleEventKind.marker, payload: try JSONEncoder().encode(envelope))
}
private func journal(state: A17LifecycleMarker.State = .running) throws -> [M3ActionEvent] {
    [try markerEvent(state: state), try checkpointEvent()]
}
private final class RecoveryReaderFixture {
    let root: URL
    var repository: CoreDataM3DataRepository
    init(snapshot: M3DataSnapshot? = nil) throws {
        root = URL(fileURLWithPath: "/private/tmp/gl-recovery-reader-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: "authority.sqlite"))
        try repository.install(snapshot ?? nativeSnapshot())
    }
    func authorityBytes() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for name in ["authority.sqlite", "authority.sqlite-wal"] {
            let url = root.appending(path: name)
            if FileManager.default.fileExists(atPath: url.path) { result[name] = try Data(contentsOf: url) }
        }
        return result
    }
    func reopen() throws {
        let url = repository.storeURL; try repository.shutdown()
        repository = try CoreDataM3DataRepository.open(storeURL: url)
    }
    func remove() { try? repository.shutdown(); try? FileManager.default.removeItem(at: root) }
}
