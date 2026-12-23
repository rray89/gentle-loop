import Foundation
import GentleLoopCore

/// A closed content contract for the existing clear operation. These values
/// attest supported payloads only; they carry no root or mutation authority.
enum M3RetentionSupportedAuthority {
    enum Failure: Error, Equatable {
        case unsupportedField(String), unsupportedReceipt, unsupportedEvent, eligibleHistory
    }
    enum Phase { case beforeClear, completed }
    struct Evidence: Codable, Equatable, Sendable {
        let version: Int
        let snapshotDigest: String
        let quarantineDigests: [String]
        let quarantineCount: Int
        let quarantineAction: String
    }

    static func inspect(_ snapshot: M3DataSnapshot, cutoff: Date, phase: Phase) throws -> Evidence {
        guard cutoff.timeIntervalSinceReferenceDate.isFinite else { throw M3HistoryRetentionError.invalidManifest }
        try CoreDataM3DataRepository.validateHistorySnapshot(snapshot)
        if try M3NativeReceiptAuthority.audit(snapshot) != nil {
            throw Failure.unsupportedField("native-session-lineage")
        }
        guard snapshot.actionReceipts.isEmpty else { throw Failure.unsupportedReceipt }
        guard snapshot.actionEvents.isEmpty else { throw Failure.unsupportedEvent }
        if let runtime = snapshot.runtime {
            let configuration = try decode(GentleLoopConfiguration.self, runtime.configuration, "runtime.configuration")
            guard configuration.schemaVersion == GentleLoopConfiguration.currentSchemaVersion else {
                throw Failure.unsupportedField("runtime.configuration.version")
            }
            try configuration.validate()
            if let bytes = runtime.onboarding {
                let value = try decode(OnboardingProgress.self, bytes, "runtime.onboarding")
                guard value.schemaVersion == OnboardingProgress.currentSchemaVersion else {
                    throw Failure.unsupportedField("runtime.onboarding.version")
                }
                try value.validate()
            }
            if let bytes = runtime.session {
                let session = try decode(SessionSnapshot.self, bytes, "runtime.session")
                guard session.schemaVersion == 6 else { throw Failure.unsupportedField("runtime.session.version") }
                try FileSessionSnapshotStore.validate(session)
                if phase == .completed && M3HistoryRetention.containsEligibleSessionHistory(session.state, cutoff: cutoff) {
                    throw Failure.eligibleHistory
                }
            }
        }
        var plans: [String: SelectedDayPlan] = [:]
        for document in snapshot.planDocuments {
            plans[document.dateKey] = try decode(SelectedDayPlan.self, document.payload, "plan.payload")
        }
        for document in snapshot.reminderDocuments {
            guard let plan = plans[document.dateKey] else { throw Failure.unsupportedField("reminder.plan") }
            let values = try decode([SelectedDayPlanReminderOccurrence].self, document.payload, "reminder.payload")
            try validateReminders(values, plan: plan)
        }
        for proposal in snapshot.planProposals {
            try validateProposal(proposal.payload, id: proposal.proposalID)
        }
        for actual in snapshot.actualIntervals {
            if M3HistoryRetention.eligible(actual, cutoff: cutoff) {
                guard phase == .beforeClear else { throw Failure.eligibleHistory }
                continue // The explicit typed row action removes all attached evidence.
            }
            guard actual.evidencePayload == nil else { throw Failure.unsupportedField("actual.evidence") }
            switch actual.provenanceKind {
            case .manual, .selectedDayPlan:
                guard actual.provenancePayload == nil else { throw Failure.unsupportedField("actual.provenance") }
            case .routine:
                guard let bytes = actual.provenancePayload else { throw Failure.unsupportedField("actual.routine") }
                _ = try decode(UUID.self, bytes, "actual.routine")
            case .schedule:
                guard let bytes = actual.provenancePayload else { throw Failure.unsupportedField("actual.schedule") }
                let value = try decode(ScheduleOccurrenceID.self, bytes, "actual.schedule")
                guard value.ruleRevision >= 0, M3RetentionPayloadInspection.validDate(value.logicalLocalDate) else {
                    throw Failure.unsupportedField("actual.schedule")
                }
            }
        }
        for lifecycle in snapshot.lifecycleIntervals {
            if lifecycle.endedAt.map({ $0 <= cutoff }) ?? false {
                guard phase == .beforeClear else { throw Failure.eligibleHistory }
            } else if lifecycle.evidencePayload != nil { throw Failure.unsupportedField("lifecycle.evidence") }
        }
        if phase == .completed {
            guard snapshot.quarantine.isEmpty,
                  let retention = snapshot.retentionState,
                  retention.historyClearedBefore >= cutoff else { throw Failure.eligibleHistory }
        }
        return Evidence(version: 1, snapshotDigest: try M3HistoryCopyJournal.snapshotDigest(snapshot),
            quarantineDigests: try snapshot.quarantine.map { try M3HistoryFiles.digest(M3HistoryFiles.encode($0)) }.sorted(),
            quarantineCount: snapshot.quarantine.count, quarantineAction: "remove-owned-quarantined-history")
    }

    static func validateProposal(_ bytes: Data, id: UUID) throws {
        do {
            try M3RetentionPayloadInspection.inspectOriginalTokens(bytes)
            let canonical = try PlanProposalService.inspectStoredEnvelope(from: bytes, expectedID: id)
            try M3RetentionPayloadInspection.strictFields(bytes, encoded: canonical)
        } catch { throw Failure.unsupportedField("proposal.payload") }
    }

    static func validateReminders(_ values: [SelectedDayPlanReminderOccurrence], plan: SelectedDayPlan) throws {
        var transitions = Set<[UUID]>()
        for value in values {
            guard value.latestMinute == nil,
                  transitions.insert([value.sourceBlockID, value.nextBlockID]).inserted,
                  (1...1_439).contains(value.reminderGraceMinutes),
                  (0..<Int.max).contains(value.planRevision), value.sourceBlockID != value.nextBlockID,
                  value.currentBlockID == (value.transitionStatus == .startedNext ? value.nextBlockID : value.sourceBlockID)
            else { throw Failure.unsupportedField("reminder.normalized") }
            let validPhase: Bool
            switch value.phase {
            case .headsUpDelivered: validPhase = value.transitionStatus == .headsUpDelivered
            case .pending: validPhase = value.transitionStatus == .pending
            case .finalDelivered: validPhase = value.transitionStatus == .pendingAfterFinalReminder
            case .resolved: validPhase = [.startedNext, .skippedNext, .continuedByUser].contains(value.transitionStatus)
            }
            guard validPhase else { throw Failure.unsupportedField("reminder.phase") }
            do { _ = try SelectedDayPlanReminderRuntime(plan: plan, occurrence: value) }
            catch { throw Failure.unsupportedField("reminder.plan") }
        }
    }

    private static func decode<T: Codable>(_ type: T.Type, _ bytes: Data, _ field: String) throws -> T {
        do { return try M3RetentionPayloadInspection.strictDecode(type, from: bytes) }
        catch { throw Failure.unsupportedField(field) }
    }
}
