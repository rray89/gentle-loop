import Foundation

extension M3HistoryTrackingContext {
    /// Read only the saved configuration authority. In particular, a legacy
    /// calendar-less payload cannot borrow a zone from a plan, session or Mac.
    init(persistedConfiguration bytes: Data?) throws {
        guard let bytes else { throw M3HistoryRetentionError.contextUnavailable }
        do {
            let configuration = try JSONDecoder().decode(GentleLoopConfiguration.self, from: bytes)
            guard let calendar = configuration.workdayCalendar else {
                throw M3HistoryRetentionError.contextUnavailable
            }
            // The existing initializer validates the entire configuration and
            // named-zone membership, and hashes these exact bytes, not a re-encode.
            try self.init(configuration: bytes, anchorTimeZoneIdentifier: calendar.anchorTimeZoneIdentifier)
        } catch {
            throw M3HistoryRetentionError.contextUnavailable
        }
    }
}

/// A read-only cutoff sample, not a clear preview or a mutation capability.
struct M3HistoryTrackingSample: Equatable, Sendable {
    let sampledAt: Date
    let context: M3HistoryTrackingContext
    let cutoff: Date
    let resolutionCode: String
}

/// An already-open authority is the only input. Sampling and revalidation each
/// read the saved blob under the repository's authority lease. No sidecar is
/// consulted or created, and no configuration/calendar is established here.
struct M3PersistedHistoryTrackingContext: Sendable {
    let repository: CoreDataM3DataRepository

    func sample(at now: Date) throws -> M3HistoryTrackingSample {
        try repository.withHistoryAccess { snapshot in
            let context = try M3HistoryTrackingContext(persistedConfiguration: snapshot.runtime?.configuration)
            let resolved = try M3HistoryRetention.mondayCutoff(at: now, zoneIdentifier: context.anchorTimeZoneIdentifier)
            return M3HistoryTrackingSample(sampledAt: now, context: context,
                cutoff: resolved.cutoff, resolutionCode: resolved.code)
        }
    }

    /// This read-only check does not reserve the authority for a later write.
    /// Any future mutation must repeat it inside that mutation's own lease.
    func revalidate(_ sample: M3HistoryTrackingSample) throws {
        try repository.withHistoryAccess { snapshot in
            guard let current = try? M3HistoryTrackingContext(persistedConfiguration: snapshot.runtime?.configuration),
                  current == sample.context else {
                throw M3HistoryRetentionError.stalePreview
            }
        }
    }
}
