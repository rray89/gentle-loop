import Foundation
import GentleLoopCore

/// Native-only immutable arithmetic evidence. Its authority is the exact
/// ordered root reconstruction, never a decoded event or legacy receipt.
struct M3NativeRestExtension: Codable, Equatable, Sendable {
    static let eventKind = "m3.native-rest-extension.v1"
    let format: String
    let version: Int
    let eventID: UUID
    let childOperationID: UUID
    let parentOperationID: UUID
    let commitID: UUID
    let requestDigest: String
    let lineageID: UUID
    let executionID: UUID
    let actualStartedAt: Date
    let plannedOccurrenceID: UUID?
    let openingOperationID: UUID
    let workday: M3WorkdaySnapshot
    let configurationDigest: String
    let at: Date
    let baseEndAt: Date
    let previousEventID: UUID?
    let previousTotalSeconds: Int
    let previousEffectiveEndAt: Date
    let addedSeconds: Int
    let totalSeconds: Int
    let effectiveEndAt: Date

    static func prepare(seconds: Int, command c: M3NativeSessionCommand, origin: M3NativeSessionOrigin,
                        snapshot s: M3DataSnapshot, context: M3NativeReceiptAuthority.ReplayContext) throws -> Self {
        if let action = M3NativeAskRestAction.from(c.operation) {
            guard case let .extend(_, requested) = action, requested == seconds else { throw M3NativeSessionError.invalidAuthority }
        }
        guard let actual = M3NativeAskEpisode.current(s), actual.kind == .rest,
              let opening = context.opening(actual.executionID), opening.actual == actual,
              let w = actual.workdaySnapshot else { throw M3NativeSessionError.invalidAuthority }
        let base: Date
        if let id = actual.plannedOccurrenceID {
            guard let o = s.plannedOccurrences.first(where: { $0.occurrenceID == id }),
                  o.dateKey == w.localDayKey else { throw M3NativeSessionError.invalidAuthority }
            if M3NativeAskRestAction.from(c.operation) != nil { try M3NativeDecisionPolicy.requireAsk(o, in: s, context: context) }
            else { try M3NativeDecisionPolicy.requireAutomatic(o, in: s, context: context) }
            base = o.endsAt
        } else {
            guard let end = opening.temporaryEnd else { throw M3NativeSessionError.unsupportedMutation }
            base = end
        }
        let previous = context.progress(actual.executionID)
        let total = previous?.totalSeconds ?? 0, end = previous?.effectiveEndAt ?? base
        guard (seconds == 60 || seconds == 300), total >= 0, total <= 900 - seconds,
              [actual.startedAt, c.reading.wallTime, base, end, w.endsAt, origin.coverage.endsAt].allSatisfy({ $0.timeIntervalSinceReferenceDate.isFinite }),
              actual.startedAt <= c.reading.wallTime, c.reading.wallTime < end,
              actual.startedAt < base, base <= w.endsAt else { throw M3NativeSessionError.expiredCommand }
        let next = base.addingTimeInterval(TimeInterval(total + seconds))
        guard next.timeIntervalSinceReferenceDate.isFinite, next <= w.endsAt, next <= origin.coverage.endsAt else { throw M3NativeSessionError.unsupportedMutation }
        if let previous {
            guard previous.actualStartedAt == actual.startedAt, previous.plannedOccurrenceID == actual.plannedOccurrenceID,
                  previous.openingOperationID == opening.operationID, previous.workday == w, previous.baseEndAt == base,
                  context.allowsConfigurationContinuation(from: previous.configurationDigest, to: M3NativeWire.digest(s.runtime!.configuration)), previous.at <= c.reading.wallTime else {
                throw M3NativeSessionError.invalidJournal
            }
        }
        return .init(format: "m3-native-rest-extension", version: 1,
            eventID: M3NativeWire.id(c.operationID, M3NativeAskRestAction.from(c.operation) == nil ? "automatic-rest-extension-event" : "ask-rest-extension-event"),
            childOperationID: M3NativeWire.id(c.operationID, M3NativeAskRestAction.from(c.operation) == nil ? "automatic-rest-extension-child" : "ask-rest-extension-child"),
            parentOperationID: c.operationID, commitID: c.frameID, requestDigest: try M3NativeWire.digest(c), lineageID: origin.lineageID,
            executionID: actual.executionID, actualStartedAt: actual.startedAt, plannedOccurrenceID: actual.plannedOccurrenceID,
            openingOperationID: opening.operationID, workday: w, configurationDigest: M3NativeWire.digest(s.runtime!.configuration), at: c.reading.wallTime,
            baseEndAt: base, previousEventID: previous?.eventID, previousTotalSeconds: total, previousEffectiveEndAt: end,
            addedSeconds: seconds, totalSeconds: total + seconds, effectiveEndAt: next)
    }
}

struct M3NativeRestNumbers: Equatable, Sendable {
    let executionID: UUID
    let baseEndAt: Date
    let totalSeconds: Int
    let effectiveEndAt: Date
}
struct M3NativeRestControls: Equatable, Sendable {
    let numbers: M3NativeRestNumbers
    let availableSeconds: Set<Int>
    var expectedSettingsGeneration: UUID? = nil
    var expectedPolicyGeneration: UUID? = nil
}
