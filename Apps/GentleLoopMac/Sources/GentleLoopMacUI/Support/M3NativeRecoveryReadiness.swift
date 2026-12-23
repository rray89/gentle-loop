import Foundation
import GentleLoopCore

/// Read-only readiness. Even a valid native lineage requires owner recovery;
/// this reader never issues a running proof or performs a write.
enum M3NativeRecoveryReadiness: Sendable {
    case sessionInitializationRequired(M3NativeRecoverySample)
    case recoveryRequired(M3NativeRecoverySample)
    case blocked(M3NativeRecoveryBlock)
}

struct M3NativeRecoveryBlock: Sendable {
    enum Reason: Equatable, Sendable {
        case invalidClock, repositoryUnavailable, invalidRuntime, invalidConfiguration
        case malformedCompatibilityPayload, modeTransitionRequired, missingNamedAnchor
        case invalidAuthority, unsupportedJournal, malformedJournal, incoherentJournal
        case malformedMarker, missingHistoricalCoverage, invalidHistoricalCoverage
        case clockBeforeEvidence, unusableTemporalBoundary, labEvidence, unprovedProvenance
        case unsupportedReceipt, invalidReceipt, missingProductionCheckpoint
    }

    let reason: Reason
    /// Kept in memory/original store, never normalized or exported by this reader.
    let sample: M3NativeRecoverySample?
    /// Value-only explanation; it is never permission to apply recovery.
    let advisoryAssessment: A17EvidenceAssessment?
}

/// Raw values yield advice only; they cannot mint an attachment-bound sample.
enum M3NativeRecoveryAdvice: Equatable, Sendable {
    case sessionInitializationRequired
    case recoveryRequired
    case blocked(M3NativeRecoveryBlock.Reason, A17EvidenceAssessment? = nil)
}

struct M3NativeRecoveryReader {
    let repository: CoreDataM3DataRepository

    func observe(at reading: ClockReading) -> M3NativeRecoveryReadiness {
        guard Self.validClock(reading) else {
            return .blocked(.init(reason: .invalidClock, sample: nil, advisoryAssessment: nil))
        }
        do {
            let sample = try repository.sampleNativeRecoveryAuthority()
            switch Self.advice(for: sample.snapshot, at: reading) {
            case .sessionInitializationRequired: return .sessionInitializationRequired(sample)
            case .recoveryRequired:
                guard case let .managed(stamp) = sample.scope,
                      let audit = try M3NativeReceiptAuthority.audit(sample.snapshot),
                      audit.origin.root == M3NativeRootIdentity(stamp) else {
                    return .blocked(.init(reason: .unprovedProvenance, sample: sample, advisoryAssessment: nil))
                }
                return .recoveryRequired(sample)
            case let .blocked(reason, assessment):
                return .blocked(.init(reason: reason, sample: sample, advisoryAssessment: assessment))
            }
        } catch {
            return .blocked(.init(reason: .repositoryUnavailable, sample: nil, advisoryAssessment: nil))
        }
    }

    /// Advisory inspection never attests a store, starts a session or repairs it.
    static func advice(for snapshot: M3DataSnapshot, at reading: ClockReading) -> M3NativeRecoveryAdvice {
        guard validClock(reading) else { return .blocked(.invalidClock) }
        let now = reading.wallTime
        guard let runtime = snapshot.runtime, runtime.sessionRevision >= 0,
              runtime.sessionRevision < Int.max,
              snapshot.deviceIdentities.contains(where: { $0.deviceID == runtime.deviceID }),
              snapshot.deviceIdentities.allSatisfy({ $0.createdAt.timeIntervalSinceReferenceDate.isFinite && $0.createdAt <= now }) else {
            return .blocked(.invalidRuntime)
        }
        let configuration: GentleLoopConfiguration
        do {
            configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: runtime.configuration)
            try configuration.validate()
        } catch { return .blocked(.invalidConfiguration) }

        // Valid compatibility payload is a distinct, unsupported mode transition.
        // Never erase it or construct its coordinator to make native input pass.
        if runtime.session != nil || runtime.onboarding != nil {
            do {
                if let bytes = runtime.session {
                    let session = try JSONDecoder().decode(SessionSnapshot.self, from: bytes)
                    guard (1...SessionSnapshot.currentSchemaVersion).contains(session.schemaVersion) else {
                        return .blocked(.malformedCompatibilityPayload)
                    }
                    try FileSessionSnapshotStore.validate(session.migratedToCurrentSchema())
                    guard session.state.activeIntent?.id == runtime.activeExecutionID else {
                        return .blocked(.malformedCompatibilityPayload)
                    }
                }
                if let bytes = runtime.onboarding {
                    try JSONDecoder().decode(OnboardingProgress.self, from: bytes).validate()
                }
            } catch { return .blocked(.malformedCompatibilityPayload) }
            return .blocked(.modeTransitionRequired)
        }
        guard let anchor = configuration.workdayCalendar?.anchorTimeZoneIdentifier,
              isSupportedNamedZone(anchor) else { return .blocked(.missingNamedAnchor) }
        let open = snapshot.actualIntervals.filter { $0.endedAt == nil }
        guard open.count <= 1, runtime.activeExecutionID == open.first?.executionID else {
            return .blocked(.invalidRuntime)
        }
        let dates = snapshot.actualIntervals.flatMap { [$0.startedAt] + [$0.endedAt].compactMap { $0 } }
            + snapshot.lifecycleIntervals.flatMap { [$0.startedAt] + [$0.endedAt].compactMap { $0 } }
            + snapshot.actionEvents.map(\.occurredAt)
        guard dates.allSatisfy({ $0.timeIntervalSinceReferenceDate.isFinite }) else { return .blocked(.invalidAuthority) }
        guard dates.allSatisfy({ $0 <= now }), snapshot.retentionState.map({ $0.historyClearedBefore <= now }) ?? true else {
            return .blocked(.clockBeforeEvidence)
        }

        if M3NativeWire.contains(snapshot) {
            do {
                guard let audit = try M3NativeReceiptAuthority.audit(snapshot),
                      now <= audit.origin.coverage.endsAt else { return .blocked(.missingHistoricalCoverage) }
                try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
                return .recoveryRequired
            } catch { return .blocked(.malformedJournal) }
        }

        // A17 codecs are shared, but its Lab origin and absent production
        // provenance can never qualify this input for ordinary execution.
        let journal = snapshot.actionEvents.filter { $0.kind.hasPrefix("a17.lifecycle.") }
        if !journal.isEmpty { return inspectJournal(journal, runtimeRevision: runtime.sessionRevision, now: now) }
        let knownEvents: Set<String> = [M3PendingPayload.eventKind, M3LifecycleBoundaryCheckpoint.eventKind,
            M3AskFirstOutcomeEvent.eventKind, M3ProtectedRestState.eventKind,
            M3ProtectedRestOutcomeEvent.eventKind, M3RestExtensionCommand.eventKind]
        guard snapshot.actionEvents.allSatisfy({ knownEvents.contains($0.kind) }) else {
            return .blocked(.unsupportedJournal)
        }
        do { try validateReceiptFormats(snapshot) }
        catch let reason as ReceiptFailure { return .blocked(reason == .unsupported ? .unsupportedReceipt : .invalidReceipt) }
        catch { return .blocked(.invalidReceipt) }
        do { try CoreDataM3DataRepository.validateHistorySnapshot(snapshot) }
        catch { return .blocked(.invalidAuthority) }

        // Even no-open or already closed native history needs a production
        // checkpoint contract. None is issued by this slice.
        guard snapshot.actualIntervals.isEmpty, snapshot.lifecycleIntervals.isEmpty,
              snapshot.actionEvents.isEmpty, snapshot.actionReceipts.isEmpty,
              snapshot.reminderDocuments.isEmpty, snapshot.quarantine.isEmpty,
              snapshot.retentionState == nil, runtime.sessionRevision == 0 else {
            return .blocked(.missingProductionCheckpoint)
        }
        return .sessionInitializationRequired
    }

    /// Match the selected-day resolver's existing supported named-zone policy.
    /// Constructibility alone also accepts unsupported GMT offset identifiers.
    private static func isSupportedNamedZone(_ identifier: String) -> Bool {
        TimeZone.knownTimeZoneIdentifiers.contains(identifier)
            && TimeZone(identifier: identifier)?.identifier == identifier
    }

    private static func validClock(_ reading: ClockReading) -> Bool {
        reading.wallTime.timeIntervalSinceReferenceDate.isFinite
            && reading.continuousTime.seconds.isFinite && reading.continuousTime.seconds >= 0
    }

    private static func inspectJournal(_ events: [M3ActionEvent], runtimeRevision: Int,
                                       now: Date) -> M3NativeRecoveryAdvice {
        let labKind = "a17.lifecycle.lab-origin.v1"
        guard events.allSatisfy({ [A17LifecycleEventKind.marker, A17LifecycleEventKind.checkpoint, labKind].contains($0.kind) }) else {
            return .blocked(.unsupportedJournal)
        }
        guard Set(events.map(\.eventID)).count == events.count,
              Set(events.map(\.idempotencyKey)).count == events.count,
              events.allSatisfy({ $0.idempotencyKey == $0.eventID && $0.occurredAt.timeIntervalSinceReferenceDate.isFinite }) else {
            return .blocked(.malformedJournal)
        }
        do {
            // Decode every record, including a corrupt tail; no latest-valid fallback.
            let markers = try events.filter { $0.kind == A17LifecycleEventKind.marker }.map {
                guard let record = try A17LifecycleJournal.latestMarker(in: [$0]) else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                return record
            }
            let checkpoints = try events.filter { $0.kind == A17LifecycleEventKind.checkpoint }.map {
                guard let record = try A17LifecycleJournal.latestCheckpoint(in: [$0]) else {
                    throw M3DataRepositoryError.invalidTypedPayload
                }
                return record
            }
            guard Set(markers.map { $0.envelope.storeRevision }).count == markers.count,
                  Set(checkpoints.map { $0.checkpoint.storeRevision }).count == checkpoints.count,
                  markers.allSatisfy({ $0.envelope.storeRevision <= runtimeRevision }),
                  checkpoints.allSatisfy({ $0.checkpoint.storeRevision <= runtimeRevision }) else {
                return .blocked(.incoherentJournal)
            }
            for marker in markers {
                if let checkpoint = checkpoints.first(where: { $0.checkpoint.storeRevision == marker.envelope.storeRevision }),
                   marker.event.occurredAt != checkpoint.checkpoint.at { return .blocked(.incoherentJournal) }
            }
            let checkpoint = try A17LifecycleJournal.latestCheckpoint(in: events)?.checkpoint
            let bytes = try A17LifecycleJournal.latestMarkerBytes(in: events)
            let assessment = A17LifecycleEvidenceClassifier.classify(markerBytes: bytes, checkpoint: checkpoint, now: now)
            // Every inner marker is checked too: an older malformed record is
            // not erased by a newer valid marker. The original sample retains it.
            for record in markers {
                guard let bytes = record.envelope.markerBytes else { continue }
                guard let marker = try? JSONDecoder().decode(A17LifecycleMarker.self, from: bytes) else {
                    return .blocked(.malformedMarker, assessment)
                }
                guard marker.version == A17LifecycleMarker.currentVersion else {
                    return .blocked(.unsupportedJournal, assessment)
                }
                guard marker.changedAt.timeIntervalSinceReferenceDate.isFinite,
                      marker.changedAt <= now,
                      checkpoints.first(where: { $0.checkpoint.storeRevision == record.envelope.storeRevision })
                        .map({ $0.checkpoint.sessionID == marker.sessionID }) ?? true else {
                    return .blocked(.incoherentJournal, assessment)
                }
            }
            guard let checkpoint else { return .blocked(.missingProductionCheckpoint, assessment) }
            guard checkpoint.at < now else { return .blocked(.unusableTemporalBoundary, assessment) }
            guard !checkpoint.historicalDays.isEmpty else { return .blocked(.missingHistoricalCoverage, assessment) }
            guard checkpoint.historicalDays.allSatisfy({ day in
                isSupportedNamedZone(day.workday.timeZoneIdentifier)
                    && SelectedDayPlanDate(iso8601Date: day.workday.localDayKey)?.storageKey == day.workday.localDayKey
            }) else { return .blocked(.invalidHistoricalCoverage, assessment) }
            if let bytes, let marker = try? JSONDecoder().decode(A17LifecycleMarker.self, from: bytes) {
                guard marker.version == A17LifecycleMarker.currentVersion else { return .blocked(.unsupportedJournal, assessment) }
                guard marker.changedAt.timeIntervalSinceReferenceDate.isFinite,
                      marker.changedAt <= now, marker.sessionID == checkpoint.sessionID else {
                    return .blocked(.incoherentJournal, assessment)
                }
            } else if bytes != nil { return .blocked(.malformedMarker, assessment) }
            guard assessment.boundedGap != nil else { return .blocked(.unusableTemporalBoundary, assessment) }
            return .blocked(events.contains(where: { $0.kind == labKind }) ? .labEvidence : .unprovedProvenance, assessment)
        } catch { return .blocked(.malformedJournal) }
    }

    private enum ReceiptFailure: Error { case unsupported, invalid }

    private static func validateReceiptFormats(_ snapshot: M3DataSnapshot) throws {
        let decoder = JSONDecoder()
        for receipt in snapshot.actionReceipts {
            if M3DayBoundaryAuthority.hasRequestFormatMarker(in: receipt.requestData) {
                _ = try M3DayBoundaryAuthority.validatedResult(receipt: receipt, receipts: snapshot.actionReceipts,
                    runtimeRevision: snapshot.runtime?.sessionRevision)
            } else if M3RestExtensionCommand.hasRequestFormatMarker(in: receipt.requestData) {
                let command = try decoder.decode(M3RestExtensionCommand.self, from: receipt.requestData)
                guard command.operationID == receipt.operationID else { throw ReceiptFailure.invalid }
                try command.validateShape()
            } else if M3ProtectedRestTransitionCommand.hasRequestFormatMarker(in: receipt.requestData) {
                let command = try decoder.decode(M3ProtectedRestTransitionCommand.self, from: receipt.requestData)
                guard command.operationID == receipt.operationID else { throw ReceiptFailure.invalid }
                try command.validateShape()
            } else if let command = try? decoder.decode(M3ActualTransition.self, from: receipt.requestData) {
                guard command.operationID == receipt.operationID, let context = command.runtimeContext else {
                    throw ReceiptFailure.unsupported
                }
                try context.validateShape(for: command)
            } else if let command = try? decoder.decode(M3AskFirstTransitionCommand.self, from: receipt.requestData) {
                guard command.operationID == receipt.operationID else { throw ReceiptFailure.invalid }
                try command.validateShape()
            } else if let command = try? decoder.decode(M3LifecycleBoundaryCommand.self, from: receipt.requestData) {
                guard command.operationID == receipt.operationID else { throw ReceiptFailure.invalid }
                try command.validateShape()
            } else { throw ReceiptFailure.unsupported }
        }
    }
}
