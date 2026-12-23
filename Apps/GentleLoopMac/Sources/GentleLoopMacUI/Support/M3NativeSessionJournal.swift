import CryptoKit
import Foundation
import GentleLoopCore

enum M3NativeSessionError: Error, Equatable, Sendable {
    case unsupportedInput, invalidJournal, invalidAuthority, expiredCommand, clockBeforeEvidence
    case missingCoverage, unsupportedMutation, duplicateOperation, injectedFailure
    /// The run is being handed off at an instant its own reading has reached:
    /// no fresh command but its clean exit is built (see `M3NativeSessionOwner.handOff`).
    case handoffReached
}

enum M3NativeWire {
    static let originKind = "m3.native-session.origin.v1"
    static let commitKind = "m3.native-session.commit.v1"
    static let requestFormat = "m3-native-session-operation"
    static let resultFormat = "m3-native-session-result"
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return try e.encode(value)
    }
    static func decode<T: Codable>(_ type: T.Type, _ data: Data) throws -> T {
        try M3RetentionPayloadInspection.strictDecode(type, from: data)
    }
    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    static func digest<T: Encodable>(_ value: T) throws -> String { digest(try encode(value)) }
    static func id(_ operation: UUID, _ label: String) -> UUID {
        var b = Array(SHA256.hash(data: Data("\(operation.uuidString):native-session-v1:\(label)".utf8)).prefix(16))
        b[6] = (b[6] & 0x0f) | 0x50; b[8] = (b[8] & 0x3f) | 0x80
        return UUID(uuid: (b[0],b[1],b[2],b[3],b[4],b[5],b[6],b[7],b[8],b[9],b[10],b[11],b[12],b[13],b[14],b[15]))
    }
    static func contains(_ snapshot: M3DataSnapshot) -> Bool {
        snapshot.actionEvents.contains { $0.kind.hasPrefix("m3.native-session.") || $0.kind.hasPrefix("m3.native-rest-extension.") || $0.kind.hasPrefix("m3.native-protected-rest.") }
            || snapshot.actionReceipts.contains { isRoot($0.requestData) }
    }
    static func isRoot(_ data: Data) -> Bool {
        if let format = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["format"] as? String,
           (format.hasPrefix("m3-native-session-") || format.hasPrefix("m3-native-rest-extension") || format.hasPrefix("m3-native-protected-rest")) { return true }
        // Classification must preserve a known namespace even when malformed
        // JSON or duplicate format keys would hide it from dictionary parsing.
        // Decode string tokens individually so escaped key/value bytes count.
        guard let text = String(data: data, encoding: .utf8),
              let pairs = try? NSRegularExpression(pattern: #"("(?:\\.|[^"\\])*")\s*:\s*("(?:\\.|[^"\\])*")"#) else { return false }
        let decoder = JSONDecoder()
        for pair in pairs.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let key = Range(pair.range(at: 1), in: text), let value = Range(pair.range(at: 2), in: text),
                  let decodedKey = try? decoder.decode(String.self, from: Data(text[key].utf8)), decodedKey == "format",
                  let decodedValue = try? decoder.decode(String.self, from: Data(text[value].utf8)),
                  (decodedValue.hasPrefix("m3-native-session-") || decodedValue.hasPrefix("m3-native-rest-extension") || decodedValue.hasPrefix("m3-native-protected-rest")) else { continue }
            return true
        }
        return false
    }
    static func valid(_ r: ClockReading) -> Bool {
        r.wallTime.timeIntervalSinceReferenceDate.isFinite && r.continuousTime.seconds.isFinite
            && r.continuousTime.seconds >= 0
    }
}

struct M3NativeRootIdentity: Codable, Equatable, Sendable {
    let rootID: UUID; let epoch: Int; let generation: UInt64
    init(_ stamp: StorageRootStamp) { rootID = stamp.rootID; epoch = stamp.epoch; generation = stamp.generation }
}

struct M3NativeCoverage: Codable, Equatable, Sendable {
    struct Day: Codable, Equatable, Sendable {
        let dateKey: String
        /// nil is an explicit disabled-day fact, never an omitted day.
        let workday: M3WorkdaySnapshot?
        let occurrences: [M3PlannedOccurrence]
    }
    let version: Int
    let startsAt: Date; let endsAt: Date
    let anchor: String; let databaseVersion: String
    let days: [Day]
    var historicalDays: [A17HistoricalDaySnapshot] {
        days.compactMap { d in d.workday.map { w in
            .init(id: M3NativeWire.id(w.ruleID, w.localDayKey), workday: w, plannedOccurrences: d.occurrences)
        } }
    }
    static func capture(_ snapshot: M3DataSnapshot, at now: Date) throws -> Self {
        guard let runtime = snapshot.runtime,
              try M3NativeWire.decode(GentleLoopConfiguration.self, runtime.configuration).protectedApplications.isEmpty else {
            throw M3NativeSessionError.unsupportedInput
        }
        return try chronology(snapshot, at: now)
    }
    /// Pure chronology is not live source/execution admission.
    static func chronology(_ snapshot: M3DataSnapshot, at now: Date) throws -> Self {
        guard now.timeIntervalSinceReferenceDate.isFinite, let runtime = snapshot.runtime else {
            throw M3NativeSessionError.unsupportedInput
        }
        let config = try M3NativeWire.decode(GentleLoopConfiguration.self, runtime.configuration)
        try config.validate()
        guard let anchor = config.workdayCalendar?.anchorTimeZoneIdentifier,
              TimeZone.knownTimeZoneIdentifiers.contains(anchor),
              let zone = TimeZone(identifier: anchor), zone.identifier == anchor,
              let database = M3SelectedDayResolutionDatabase.system.sample() else {
            throw M3NativeSessionError.unsupportedInput
        }
        let current = WorkdayCalendar.date(at: now, in: zone)
        let next = try WorkdayCalendar.day(after: current)
        let endDay = try WorkdayCalendar.day(after: next)
        let end = try SelectedDayPlanTime.instant(on: endDay, minute: 0, in: zone)
        // Calendar arithmetic enumerates the prior civil date without assuming a 24h day.
        var civil = Calendar(identifier: .gregorian); civil.timeZone = .gmt
        let noon = try SelectedDayPlanTime.instant(on: current, minute: 720, in: .gmt)
        guard let previousNoon = civil.date(byAdding: .day, value: -1, to: noon) else {
            throw M3NativeSessionError.missingCoverage
        }
        let previous = WorkdayCalendar.date(at: previousNoon, in: .gmt)
        let days = try [previous, current, next].map { date -> Day in
            let workday = try config.workday(for: date)
            // Same-date calendar contract, including its legal 1440 endpoint.
            guard workday.isValid else { throw M3NativeSessionError.unsupportedInput }
            let window = try config.workWindow(on: date, fallbackTimeZone: zone)
            let occurrences = snapshot.plannedOccurrences.filter { $0.dateKey == date.storageKey }
                .sorted { $0.startsAt < $1.startsAt }
            if let window {
                let w = M3DayBoundaryService.workday(window)
                guard w.startsAt < w.endsAt, occurrences.allSatisfy({
                    $0.anchorTimeZoneIdentifier == anchor && $0.startsAt >= w.startsAt && $0.endsAt <= w.endsAt
                }) else { throw M3NativeSessionError.missingCoverage }
                return .init(dateKey: date.storageKey, workday: w, occurrences: occurrences)
            }
            guard occurrences.isEmpty else { throw M3NativeSessionError.missingCoverage }
            return .init(dateKey: date.storageKey, workday: nil, occurrences: [])
        }
        let windows = days.compactMap(\.workday)
        guard zip(windows, windows.dropFirst()).allSatisfy({ $0.endsAt <= $1.startsAt }) else {
            throw M3NativeSessionError.missingCoverage
        }
        return .init(version: 1, startsAt: now, endsAt: end, anchor: anchor, databaseVersion: database, days: days)
    }
    func workday(at now: Date) -> M3WorkdaySnapshot? {
        days.compactMap(\.workday).first { $0.startsAt <= now && now < $0.endsAt }
    }
    func current(at now: Date, executionID: UUID) throws -> M3ActualInterval? {
        guard now >= startsAt, now <= endsAt else { throw M3NativeSessionError.missingCoverage }
        guard now < endsAt, let day = days.first(where: { $0.workday.map { $0.startsAt <= now && now < $0.endsAt } ?? false }),
              let workday = day.workday else { return nil }
        let candidates = day.occurrences.filter { $0.startsAt <= now && now < $0.endsAt }
        guard candidates.count <= 1 else { throw M3NativeSessionError.invalidJournal }
        let o = candidates.first
        return .init(executionID: executionID, kind: o.map { $0.kind == .focus ? .focus : .rest } ?? .idle,
            startedAt: now, endedAt: nil, plannedOccurrenceID: o?.occurrenceID,
            reasonCode: "nativeSessionCurrentTime", workdaySnapshot: workday)
    }
    /// What a startup command enters at `now`: the block in progress; Idle
    /// when the command skips that block; nothing when the run's first
    /// reconcile is to enter it by the run's start policy.
    func startup(at now: Date, executionID: UUID, skipping skipped: UUID?,
                 enteringByPolicy entered: UUID? = nil) throws -> M3ActualInterval? {
        guard let raw = try current(at: now, executionID: executionID) else { return nil }
        if let entered, raw.plannedOccurrenceID == entered { return nil }
        guard let skipped, raw.plannedOccurrenceID == skipped else { return raw }
        return .init(executionID: raw.executionID, kind: .idle, startedAt: raw.startedAt, endedAt: nil,
            plannedOccurrenceID: nil, reasonCode: raw.reasonCode, workdaySnapshot: raw.workdaySnapshot)
    }
}

struct M3NativeSessionOrigin: Codable, Equatable, Sendable {
    let version: Int; let lineageID: UUID; let operationID: UUID; let eventID: UUID
    let root: M3NativeRootIdentity; let deviceID: UUID
    let domain: String; let executorScope: String
    let configurationDigest: String; let planDigest: String; let deviceDigest: String
    let initialPlanLocks: [String: [UUID]]
    let coverage: M3NativeCoverage
    var protectedEnrollment: M3NativeProtectedEnrollment? = nil
}

enum M3NativeActualIntent: String, Codable, Equatable, Sendable {
    case manualFocus, manualRest, endTemporary, leaveTracking
}

enum M3NativeSessionOperation: Codable, Equatable, Sendable {
    case beginOrRecover
    case actual(M3NativeActualIntent)
    case automaticBoundary
    case cleanExit
    case lifecycle
    case askEpisode(M3NativeAskOperation)
    case automaticEpisode(M3NativeAutomaticOperation)
    case protectedEpisode(M3NativeProtectedOperation)
    case protectedSettings(M3NativeProtectedSettingsChange)
    case executionPolicy(M3NativeExecutionPolicyChange)
    case globalEpisode(M3NativeGlobalOperation)
}

struct M3NativeSessionCommand: Codable, Equatable, Sendable {
    let format: String; let version: Int
    let operationID: UUID; let operation: M3NativeSessionOperation
    let root: M3NativeRootIdentity; let deviceID: UUID
    let domain: String; let executorScope: String; let process: String
    let reading: ClockReading
    let expectedRevision: Int; let expectedStateDigest: String; let previousCommitDigest: String?
    var lifecycleRequest: M3NativeLifecycleRequest? = nil
    var protectedEnrollment: M3NativeProtectedEnrollment? = nil
    var frontmostRequest: M3NativeFrontmostRequest? = nil
    var expectedSettingsGeneration: UUID? = nil
    var settingsHandover: M3NativeProtectedSettingsHandover? = nil
    var expectedPolicyGeneration: UUID? = nil
    /// Only on a run's startup commands (its begin and its lifecycle
    /// baseline): the planned block in progress at the reading is not entered.
    /// Its remaining time is Idle and the run follows the next block normally.
    /// The planner app sets it when reminders resume inside a block.
    var skippedOccurrenceID: UUID? = nil
    /// Set (true) with `skippedOccurrenceID` on every startup command that
    /// carries one: the skip holds for the rest of the run, so a later return
    /// inside that block (an unlock, a relaunch baseline) keeps its time Idle.
    /// A skip without it, as in journals written before it existed (the
    /// 61425a9 build), applies to its own startup command only, which is how
    /// those journals were derived and committed.
    var skipHoldsAcrossReturns: Bool? = nil
    /// Only on a run's startup commands: the planned block in progress at the
    /// reading is not entered by the startup itself. The run's first
    /// reconcile enters it by the run's start policy (Ask, or Auto Start with
    /// its rest screen), as at a workday's start. The planner app sets it when
    /// a changed plan takes over at a Rest's end.
    var policyEntryOccurrenceID: UUID? = nil
    var isExecutionPolicy: Bool { if case .executionPolicy = operation { return true }; return false }
    var isAuthoredSettings: Bool { isProtectedSettings || isExecutionPolicy }
    var isGlobalEpisode: Bool { if case .globalEpisode = operation { return true }; return false }
    var isProtectedSettings: Bool { if case .protectedSettings = operation { return true }; return false }
    var isLifecycleBaseline: Bool { operation == .lifecycle && lifecycleRequest?.facts.first?.baseline == true }
    init(operationID: UUID, operation: M3NativeSessionOperation, binding: M3NativeExecutorBinding,
         reading: ClockReading, snapshot: M3DataSnapshot, audit: M3NativeReceiptAuthority?,
         lifecycleRequest: M3NativeLifecycleRequest? = nil, protectedEnrollment: M3NativeProtectedEnrollment? = nil,
         frontmostRequest: M3NativeFrontmostRequest? = nil) throws {
        format = M3NativeWire.requestFormat; version = 1; self.operationID = operationID; self.operation = operation
        root = binding.root; deviceID = try Self.device(snapshot)
        domain = binding.domain; executorScope = binding.executorScope; process = binding.process
        self.reading = reading; expectedRevision = snapshot.runtime?.sessionRevision ?? -1
        expectedStateDigest = try M3NativeReceiptAuthority.stateDigest(snapshot)
        previousCommitDigest = audit?.latestDigest; self.lifecycleRequest = lifecycleRequest
        self.protectedEnrollment = protectedEnrollment; self.frontmostRequest = frontmostRequest
        expectedSettingsGeneration = audit?.context.settingsGeneration
        expectedPolicyGeneration = audit?.context.policyGeneration
    }
    private static func device(_ s: M3DataSnapshot) throws -> UUID {
        guard let value = s.runtime?.deviceID else { throw M3NativeSessionError.unsupportedInput }; return value
    }
    var frameID: UUID { M3NativeWire.id(operationID, "frame") }
    var executionID: UUID { M3NativeWire.id(operationID, "current") }
    var boundaryIDs: M3DayBoundaryIdentities {
        .init(boundary: M3NativeWire.id(operationID, "boundary"), closePending: M3NativeWire.id(operationID, "closePending"),
              closeActual: M3NativeWire.id(operationID, "closeActual"), enter: M3NativeWire.id(operationID, "enter"),
              execution: executionID, pending: M3NativeWire.id(operationID, "pending"))
    }
}

/// An absent point is independently audited. It is never an interval or a retention tombstone.
struct M3NativeRetiredPoint: Codable, Equatable, Sendable {
    let original: M3ActualInterval
    let openingOperationID: UUID
    let checkpointCommitID: UUID
    let at: Date
}

/// The complete immutable effect graph retains its exact Codable wire. A
/// reference-sized envelope avoids repeated large by-value copies in replay.
final class M3NativeSessionEffects: Codable, Equatable, Sendable {
    let newActuals: [M3ActualInterval]
    let closedActuals: [M3ActualInterval]
    let retiredPoints: [M3NativeRetiredPoint]
    let newLifecycle: [M3LifecycleInterval]
    let children: [M3ActionReceipt]
    let revisionOwners: [UUID]
    let lifecycle: M3NativeLifecycleEffects?
    let askEpisode: M3NativeAskEffects?
    let automatic: M3NativeAutomaticEffects?
    let protectedRest: M3NativeProtectedEffects?
    let protectedSettings: M3NativeProtectedSettingsEffects?
    let executionPolicy: M3NativeExecutionPolicyEffects?
    let globalEpisode: M3NativeGlobalEffects?
    init(
        newActuals: [M3ActualInterval],
        closedActuals: [M3ActualInterval],
        retiredPoints: [M3NativeRetiredPoint],
        newLifecycle: [M3LifecycleInterval],
        children: [M3ActionReceipt],
        revisionOwners: [UUID],
        lifecycle: M3NativeLifecycleEffects? = nil,
        askEpisode: M3NativeAskEffects? = nil,
        automatic: M3NativeAutomaticEffects? = nil,
        protectedRest: M3NativeProtectedEffects? = nil,
        protectedSettings: M3NativeProtectedSettingsEffects? = nil,
        executionPolicy: M3NativeExecutionPolicyEffects? = nil,
        globalEpisode: M3NativeGlobalEffects? = nil
    ) {
        self.newActuals = newActuals
        self.closedActuals = closedActuals
        self.retiredPoints = retiredPoints
        self.newLifecycle = newLifecycle
        self.children = children
        self.revisionOwners = revisionOwners
        self.lifecycle = lifecycle
        self.askEpisode = askEpisode
        self.automatic = automatic
        self.protectedRest = protectedRest
        self.protectedSettings = protectedSettings
        self.executionPolicy = executionPolicy
        self.globalEpisode = globalEpisode
    }
    static func == (lhs: M3NativeSessionEffects, rhs: M3NativeSessionEffects) -> Bool {
        lhs.newActuals == rhs.newActuals
            && lhs.closedActuals == rhs.closedActuals
            && lhs.retiredPoints == rhs.retiredPoints
            && lhs.newLifecycle == rhs.newLifecycle
            && lhs.children == rhs.children
            && lhs.revisionOwners == rhs.revisionOwners
            && lhs.lifecycle == rhs.lifecycle
            && lhs.askEpisode == rhs.askEpisode
            && lhs.automatic == rhs.automatic
            && lhs.protectedRest == rhs.protectedRest
            && lhs.protectedSettings == rhs.protectedSettings
            && lhs.executionPolicy == rhs.executionPolicy
            && lhs.globalEpisode == rhs.globalEpisode
    }
}

struct M3NativeSessionReceipt: Codable, Equatable, Sendable {
    let format: String; let version: Int; let operationID: UUID; let commitID: UUID
    let sessionID: UUID; let revision: Int; let activeExecutionID: UUID?
    let effects: M3NativeSessionEffects
}

struct M3NativeSessionCommit: Codable, Equatable, Sendable {
    let version: Int; let ordinal: Int; let lineageID: UUID
    let command: M3NativeSessionCommand
    let marker: A17LifecycleMarker
    let checkpoint: A17LastValidCheckpoint
    let requestDigest: String; let resultDigest: String
    let planDigest: String
    var lifecycleState: M3NativeLifecycleState? = nil
    var askProfile: String? = nil
    var automaticProfile: String? = nil
    var globalPolicy: M3NativeGlobalPolicyState? = nil
}

extension M3NativeSessionEffects {
    var pendingCleanup: M3NativePendingCleanup? { globalEpisode?.cleanup ?? askEpisode?.cleanup }
    var runtimeEvents: [M3ActionEvent] { globalEpisode?.events ?? askEpisode?.events ?? automatic?.events ?? protectedRest?.events ?? [] }
}

extension M3NativeSessionOperation {
    var isGlobalRuntime: Bool { if case .globalEpisode = self { return true }; return false }
}
