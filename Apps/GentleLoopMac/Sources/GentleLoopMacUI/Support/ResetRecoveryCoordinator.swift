import Foundation

import GentleLoopCore

enum ResetRecoveryError: Error, Equatable {
    case unsupportedSchemaVersion(Int)
    case invalidPlan
}

enum ResetRecoveryPhase: Int, CaseIterable, Sendable {
    case launchAtLogin
    case configuration
    case onboarding
    case session
    case selectedDayPlans
    case diagnostics
    case entitlement
}

struct ResetRecoveryPlan: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let configuration: GentleLoopConfiguration
    let onboardingProgress: OnboardingProgress

    init(
        configuration: GentleLoopConfiguration,
        onboardingProgress: OnboardingProgress
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.configuration = configuration
        self.onboardingProgress = onboardingProgress
    }

    /// The setup progress recovery restores. A marker written before
    /// `OnboardingProgress.afterReset` existed still describes a Reset, so
    /// it resumes automation at Finish Setup too.
    var onboardingProgressToRestore: OnboardingProgress {
        var progress = onboardingProgress
        progress.requestAutomationResumeOnCompletion()
        return progress
    }

    func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw ResetRecoveryError.unsupportedSchemaVersion(
                schemaVersion
            )
        }
        do {
            try configuration.validate()
            try onboardingProgress.validate()
        } catch {
            throw ResetRecoveryError.invalidPlan
        }
        guard
            configuration.scheduleRules.isEmpty,
            configuration.interruptionProtection
                .excludedBundleIdentifiers.isEmpty,
            configuration.workdayRules.allSatisfy({ !$0.enabled }),
            !onboardingProgress.isCompleted,
            onboardingProgress.currentStep == .value,
            !onboardingProgress.launchAtLoginEnabled
        else {
            throw ResetRecoveryError.invalidPlan
        }
    }
}

enum ResetRecoveryCoordinator {
    static let markerFilename = "reset-in-progress-v1.json"

    @discardableResult
    static func begin(
        in dataStoreURL: URL?,
        configuration: GentleLoopConfiguration,
        onboardingProgress: OnboardingProgress,
        admission: StorageRootAdmission? = nil
    ) throws -> Bool {
        guard let dataStoreURL else {
            return false
        }
        let plan = ResetRecoveryPlan(
            configuration: configuration,
            onboardingProgress: onboardingProgress
        )
        try plan.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(plan)
        try withMarkerWriteLock(in: dataStoreURL, admission: admission) {
            try data.write(to: markerURL(in: dataStoreURL), options: .atomic)
        }
        return true
    }

    @discardableResult
    @MainActor
    static func resumeIfNeeded(
        in dataStoreURL: URL?,
        at reading: ClockReading,
        timeZoneIdentifier: String,
        launchAtLoginManager: any LaunchAtLoginManaging,
        through finalPhase: ResetRecoveryPhase? = nil,
        admission: StorageRootAdmission? = nil
    ) throws -> Bool {
        guard
            let dataStoreURL,
            FileManager.default.fileExists(
                atPath: markerURL(in: dataStoreURL).path
            )
        else {
            return false
        }
        return try StorageRootAdmission.withCall(at: dataStoreURL, admission: admission,
                                                borrowing: try admission?.borrowedPermit()) { _ in
            let plan = try loadPlan(in: dataStoreURL)
            let lastPhase = finalPhase ?? .entitlement
            let m3Repository = try existingM3Repository(in: dataStoreURL, admission: admission)

            let result = Result<Bool, Error> {
                if let m3Repository, finalPhase == nil {
                    try launchAtLoginManager.setEnabled(false)
                    let snapshot = SessionSnapshot(
                        state: freshSessionState(),
                        lastDurableObservation: reading,
                        greatestTrustedWallTime: reading.wallTime,
                        processLifecycle: .orderlyShutdown,
                        timeZoneIdentifier: timeZoneIdentifier
                    )
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys]
                    try m3Repository.resetAuthority(
                        configuration: try encoder.encode(plan.configuration),
                        onboarding: try encoder.encode(plan.onboardingProgressToRestore),
                        session: try encoder.encode(snapshot)
                    )
                    _ = try stageSelectedDayPlans(in: dataStoreURL, admission: admission)
                    try FileLocalDiagnosticsStorage(
                        url: dataStoreURL.appending(
                            path: "diagnostics-v1.json",
                            directoryHint: .notDirectory
                        ), admission: admission
                    ).removeAll()
                    try FileEntitlementLedgerStore(
                        url: dataStoreURL.appending(
                            path: "entitlement-v1.json",
                            directoryHint: .notDirectory
                        ), admission: admission
                    ).clearForReset()
                    return true
                }

                for phase in ResetRecoveryPhase.allCases
                where phase.rawValue <= lastPhase.rawValue
                {
                    switch phase {
                    case .launchAtLogin:
                        try launchAtLoginManager.setEnabled(false)
                    case .configuration:
                        if let m3Repository {
                            try M3GentleLoopConfigurationStore(
                                repository: m3Repository
                            ).replaceForReset(plan.configuration)
                        } else {
                            try FileGentleLoopConfigurationStore(
                                url: dataStoreURL.appending(
                                    path: "configuration-v1.json",
                                    directoryHint: .notDirectory
                                )
                            ).replaceForReset(plan.configuration)
                        }
                    case .onboarding:
                        if let m3Repository {
                            try M3OnboardingProgressStore(
                                repository: m3Repository
                            ).replaceForReset(plan.onboardingProgressToRestore)
                        } else {
                            try FileOnboardingProgressStore(
                                url: dataStoreURL.appending(
                                    path: "onboarding-v1.json",
                                    directoryHint: .notDirectory
                                )
                            ).replaceForReset(plan.onboardingProgressToRestore)
                        }
                    case .session:
                        let snapshot = SessionSnapshot(
                            state: freshSessionState(),
                            lastDurableObservation: reading,
                            greatestTrustedWallTime: reading.wallTime,
                            processLifecycle: .orderlyShutdown,
                            timeZoneIdentifier: timeZoneIdentifier
                        )
                        if let m3Repository {
                            try M3SessionSnapshotStore(
                                repository: m3Repository
                            ).replaceForReset(snapshot)
                        } else {
                            try FileSessionSnapshotStore(
                                url: dataStoreURL.appending(
                                    path: "session-v1.json",
                                    directoryHint: .notDirectory
                                )
                            ).replaceForReset(snapshot)
                        }
                    case .selectedDayPlans:
                        if let m3Repository {
                            try m3Repository.clearPlansAndReminders()
                        }
                        _ = try stageSelectedDayPlans(in: dataStoreURL, admission: admission)
                    case .diagnostics:
                        try FileLocalDiagnosticsStorage(
                            url: dataStoreURL.appending(
                                path: "diagnostics-v1.json",
                                directoryHint: .notDirectory
                            ), admission: admission
                        ).removeAll()
                    case .entitlement:
                        try FileEntitlementLedgerStore(
                            url: dataStoreURL.appending(
                                path: "entitlement-v1.json",
                                directoryHint: .notDirectory
                            ), admission: admission
                        ).clearForReset()
                    }
                }
                return true
            }
            // Detach before releasing the outer call permit, on success and error.
            // Failed detach propagates and retains the attachment pin.
            try m3Repository?.shutdown()
            return try result.get()

        }
    }

    static func complete(in dataStoreURL: URL?, admission: StorageRootAdmission? = nil) throws {
        guard
            let dataStoreURL,
            FileManager.default.fileExists(
                atPath: markerURL(in: dataStoreURL).path
            )
        else {
            return
        }
        try withMarkerWriteLock(in: dataStoreURL, admission: admission) {
            // Another completion may have finished before this lease arrived.
            guard FileManager.default.fileExists(atPath: markerURL(in: dataStoreURL).path) else { return }
            try FileManager.default.removeItem(at: markerURL(in: dataStoreURL))
        }
    }

    /// Covers only marker file mutations. `commitSelectedDayPlanReset` already
    /// holds legacy, so taking M3 here preserves legacy -> M3 order. Do not wrap
    /// resume/repository calls: those enter Core Data on another context queue.
    private static func withMarkerWriteLock<T>(in root: URL, admission: StorageRootAdmission?, _ body: () throws -> T) throws -> T {
        // The current M3 lock's recursive depth is not root-specific. Reject
        // caller-held authority rather than silently borrowing another root's
        // lease or carrying it across a future context hop.
        guard !M3AuthorityLock.isHeldByCurrentThread else {
            throw M3DataRepositoryError.storeUnavailable
        }
        return try StorageRootAdmission.withCall(at: root, admission: admission,
                                                borrowing: try admission?.borrowedPermit()) { _ in
            try M3AuthorityLock.withLock(at: root, body)
        }
    }

    static func isPending(in dataStoreURL: URL?) -> Bool {
        guard let dataStoreURL else {
            return false
        }
        return FileManager.default.fileExists(
            atPath: markerURL(in: dataStoreURL).path
        )
    }

    static func freshSessionState() -> SessionState {
        SessionState(
            activeIntent: nil,
            automation: .paused(until: .indefinitely),
            completedIntents: [],
            routineCompletedFocusCount: 0,
            commandResultsByID: [:]
        )
    }

    @discardableResult
    static func stageSelectedDayPlans(in dataStoreURL: URL?, admission: StorageRootAdmission? = nil) throws -> Bool {
        guard let dataStoreURL else {
            return false
        }
        return try FileSelectedDayPlanStore.stageForReset(
            at: selectedDayPlansURL(in: dataStoreURL), admission: admission
        )
    }

    static func restoreSelectedDayPlansAfterFailedReset(
        in dataStoreURL: URL?, admission: StorageRootAdmission? = nil
    ) throws {
        guard let dataStoreURL else {
            return
        }
        try FileSelectedDayPlanStore.restoreAfterFailedReset(
            at: selectedDayPlansURL(in: dataStoreURL), admission: admission
        )
    }

    static func discardResetSelectedDayPlans(
        in dataStoreURL: URL?, admission: StorageRootAdmission? = nil
    ) throws {
        guard let dataStoreURL else {
            return
        }
        try FileSelectedDayPlanStore.discardResetStage(
            at: selectedDayPlansURL(in: dataStoreURL), admission: admission
        )
    }

    /// Completes the durable reset marker while the plan store's reset
    /// sentinel remains locked, then removes the staged plan data. This keeps
    /// a concurrent plan writer out of the marker/data commit window.
    static func commitSelectedDayPlanReset(in dataStoreURL: URL?, admission: StorageRootAdmission? = nil) throws {
        guard let dataStoreURL else {
            return
        }
        try FileSelectedDayPlanStore.commitResetStage(
            at: selectedDayPlansURL(in: dataStoreURL), admission: admission
        ) {
            try complete(in: dataStoreURL, admission: admission)
        }
    }

    private static func selectedDayPlansURL(in dataStoreURL: URL) -> URL {
        dataStoreURL.appending(
            path: "selected-day-plans-v1",
            directoryHint: .isDirectory
        )
    }

    private static func existingM3Repository(
        in dataStoreURL: URL, admission: StorageRootAdmission?
    ) throws -> CoreDataM3DataRepository? {
        let url = dataStoreURL.appending(
            path: M3DataBootstrap.storeFilename,
            directoryHint: .notDirectory
        )
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try CoreDataM3DataRepository.open(storeURL: url, admission: admission)
    }

    private static func loadPlan(
        in dataStoreURL: URL
    ) throws -> ResetRecoveryPlan {
        let plan = try JSONDecoder().decode(
            ResetRecoveryPlan.self,
            from: Data(contentsOf: markerURL(in: dataStoreURL))
        )
        try plan.validate()
        return plan
    }

    private static func markerURL(in dataStoreURL: URL) -> URL {
        dataStoreURL.appending(
            path: markerFilename,
            directoryHint: .notDirectory
        )
    }
}
