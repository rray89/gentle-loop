import Foundation
import GentleLoopCore
import Testing
@testable import GentleLoopMacUI

@Suite("Schedule reconciliation after history clear", .serialized)
@MainActor
struct ScheduleHistoryRetentionTests {
    @Test("A cleared Sunday completion cannot be synthesized again and block Monday manual work",
        arguments: ["America/Vancouver", "GMT"], [false, true])
    func sundayCompletionAfterClear(deviceZone: String, relaunch: Bool) async throws {
        // First run the ordinary un-cleared profile as a control; then repeat
        // with clear, optionally reopening the profile before the manual action.
        for clearsHistory in [false, true] {
            try await checkSundayCompletion(deviceZone: deviceZone, clearsHistory: clearsHistory, relaunch: relaunch)
        }
    }

    private func checkSundayCompletion(deviceZone: String, clearsHistory: Bool, relaunch: Bool) async throws {
        let zone = try #require(TimeZone(identifier: deviceZone))
        let now = instant(deviceZone == "GMT" ? "2026-09-21T08:00:00Z" : "2026-09-21T07:00:00Z")
        let reading = ClockReading(wallTime: now, continuousTime: .init(scopeID: UUID(), seconds: 1_000))
        let rule = sundayRule(duration: 10 * 60, grace: 30 * 60)
        let configuration = configuration(rule: rule)
        try configuration.validate()
        let occurrence = try #require(ScheduleRecurrenceResolver.relevantOccurrences(
            at: now, rules: [rule], timeZone: zone).first)
        #expect(occurrence.id.logicalLocalDate == "2026-09-20")
        let terminal = min(occurrence.scheduledEndAt, occurrence.graceEndsAt)
        let cutoff = instant("2026-09-21T07:00:00Z")
        #expect(terminal <= cutoff)
        // Legal Sunday 23:50–24:00, with a grace window crossing midnight.
        // The resolver retains it because max(end, grace) is after Monday 00:00,
        // while the reducer finishes it at min(end, grace), at/before cutoff.
        var state = ResetRecoveryCoordinator.freshSessionState()
        state.automation = .running
        let session = SessionSnapshot(state: state, lastDurableObservation: reading,
            greatestTrustedWallTime: now, processLifecycle: .orderlyShutdown,
            timeZoneIdentifier: zone.identifier)
        try FileSessionSnapshotStore.validate(session)
        let snapshot = try M3DataSnapshot(plannedOccurrences: [], actualIntervals: [],
            runtime: .init(deviceID: UUID(), configuration: M3HistoryFiles.encode(configuration),
                session: M3HistoryFiles.encode(session),
                onboarding: M3HistoryFiles.encode(OnboardingProgress.completed(configuration: configuration,
                    launchAtLoginEnabled: false)), activeExecutionID: nil), quarantine: [])
        let f = try RetentionProductionFixture(snapshot: snapshot)
        defer { f.remove() }
        try f.close()
        var app = try AppBootstrap.make(configuration: .live, liveClock: { reading }, liveTimeZone: zone,
            liveDataStoreURL: f.root,
            liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(), makeID: UUID.init).store
        do {
            // Let ordinary runtime reconciliation produce the completion;
            // neither the completion nor a retention watermark is seeded.
            await app.synchronizeRuntime()
            let completed = try #require(app.sessionState.completedScheduleOccurrences.first)
            #expect(completed.occurrence.id == occurrence.id && completed.endedAt == terminal)
            if clearsHistory {
                let model = app.makeHistorySettingsModel()
                await model.openPreview()
                let preview = try #require(model.preview, Comment(rawValue: model.error ?? model.unavailableReason))
                #expect(preview.retention.historyClearedBefore == cutoff)
                await model.confirm()
                try #require(model.result != nil, Comment(rawValue: model.error ?? "clear failed"))
            }
            if relaunch {
                await app.prepareForOrderlyShutdown()
                app = try AppBootstrap.make(configuration: .live, liveClock: { reading }, liveTimeZone: zone,
                    liveDataStoreURL: f.root,
                    liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(), makeID: UUID.init).store
            }
            #expect(app.sessionState.completedScheduleOccurrences.isEmpty == clearsHistory)
            #expect(ScheduleRecurrenceResolver.relevantOccurrences(at: now, rules: [rule], timeZone: zone)
                .contains { $0.id == occurrence.id })
            _ = await app.send(.startFocus)
            #expect(app.sessionState.activeIntent?.source == .manual)
            #expect(app.sessionState.activeIntent?.kind == .focus)
            #expect(app.sessionState.activeIntent?.startedAt == now)
            #expect(app.sessionState.completedScheduleOccurrences.isEmpty == clearsHistory)
        } catch {
            await app.prepareForOrderlyShutdown()
            throw error
        }
        await app.prepareForOrderlyShutdown()
    }

    @Test("Legacy schedule cutoff lookup performs no authority read")
    func legacyCutoffDoesNotReadAuthority() throws {
        let directory = try RetentionTestDirectory.create()
        defer { try? FileManager.default.removeItem(at: directory.root) }
        let repository = try CoreDataM3DataRepository.open(
            storeURL: directory.root.appending(path: "data/gentle-loop-v1.sqlite"))
        #expect(repository.rootAdmission == nil)
        try repository.shutdown()
        // Any context/authority access after shutdown would throw instead.
        #expect(try repository.historyClearCutoff() == nil)
    }

    @Test("The original post-midnight-end example is refused by the current non-overnight Workday calendar")
    func overnightBlockAdmission() throws {
        let rule = sundayRule(duration: 30 * 60, grace: 5 * 60)
        let configuration = configuration(rule: rule)
        #expect(throws: ScheduleValidationError.outsideWorkWindow(rule.id, .sunday)) {
            try configuration.validate()
        }
        let overnightRules = configuration.workdayRules.map {
            WorkdayRule(id: $0.id, revision: $0.revision, weekday: $0.weekday, enabled: $0.enabled,
                localStartTime: $0.localStartTime,
                localEndTime: $0.weekday == .sunday ? .init(hour: 1, minute: 0) : $0.localEndTime)
        }
        try ScheduleValidator.validate([rule], within: overnightRules)
        var overnight = GentleLoopConfiguration(workdayRules: overnightRules,
            routineCadence: .recommended, scheduleRules: [rule])
        overnight.workdayCalendar = WorkdayCalendar(anchorTimeZoneIdentifier: "America/Vancouver",
            baselineRules: overnightRules)
        #expect(throws: GentleLoopConfigurationStoreError.invalidConfiguration) { try overnight.validate() }
    }

    @Test("Clear keeps a genuinely open crossing schedule and a current offered schedule usable",
        arguments: [false, true])
    func liveScheduleSurvivesClear(pending: Bool) async throws {
        let now = instant("2026-09-21T07:10:00Z"), scope = UUID(), intentID = UUID()
        let reading = ClockReading(wallTime: now, continuousTime: .init(scopeID: scope, seconds: 1_200))
        let zone = TimeZone(secondsFromGMT: 0)!
        let rule = ScheduleRule(id: UUID(), revision: 0, kind: .focus, weekdays: [.monday],
            localStartTime: pending ? .init(hour: 7, minute: 5) : .init(hour: 6, minute: 50),
            duration: pending ? 20 * 60 : 30 * 60, enabled: true,
            startPolicy: .notify, gracePeriod: pending ? 30 * 60 : 5 * 60, timeZoneMode: .floatingLocal)
        let workdays = Weekday.allCases.map {
            WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: $0 == .monday,
                localStartTime: .init(hour: 6, minute: 0), localEndTime: .init(hour: 18, minute: 0))
        }
        var configuration = GentleLoopConfiguration(workdayRules: workdays,
            routineCadence: .recommended, scheduleRules: [rule])
        configuration.workdayCalendar = WorkdayCalendar(anchorTimeZoneIdentifier: "America/Vancouver", baselineRules: workdays)
        try configuration.validate()
        let occurrence = try #require(ScheduleRecurrenceResolver.relevantOccurrences(at: now, rules: [rule], timeZone: zone).first)
        var state = ResetRecoveryCoordinator.freshSessionState()
        state.automation = .running
        state.lastScheduleEvaluationAt = now
        if pending {
            state.pendingScheduleOccurrence = .init(occurrence: occurrence, reason: .awaitingConfirmation,
                eligibleAt: occurrence.scheduledStartAt)
        } else {
            state.activeScheduleOccurrence = occurrence
            state.activeIntent = .init(id: intentID, kind: .focus, source: .schedule,
                clockAnchor: .init(wallStartedAt: occurrence.scheduledStartAt,
                    continuousStartedAt: .init(scopeID: scope, seconds: 0), plannedDuration: rule.duration),
                workdayInstanceID: nil, routineOccurrenceID: nil, scheduleOccurrenceID: occurrence.id)
        }
        let session = SessionSnapshot(state: state, lastDurableObservation: reading, greatestTrustedWallTime: now,
            processLifecycle: .orderlyShutdown, timeZoneIdentifier: zone.identifier)
        try FileSessionSnapshotStore.validate(session)
        let snapshot = try M3DataSnapshot(plannedOccurrences: [], actualIntervals: M3SessionSnapshotStore.actuals(from: session),
            runtime: .init(deviceID: UUID(), configuration: M3HistoryFiles.encode(configuration),
                session: M3HistoryFiles.encode(session), onboarding: M3HistoryFiles.encode(
                    OnboardingProgress.completed(configuration: configuration, launchAtLoginEnabled: false)),
                activeExecutionID: state.activeIntent?.id), quarantine: [])
        let f = try RetentionProductionFixture(snapshot: snapshot)
        defer { f.remove() }
        try f.close()
        let app = try AppBootstrap.make(configuration: .live, liveClock: { reading }, liveTimeZone: zone,
            liveDataStoreURL: f.root,
            liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(), makeID: UUID.init).store
        do {
            let model = app.makeHistorySettingsModel()
            await model.openPreview(); await model.confirm()
            try #require(model.result != nil, Comment(rawValue: model.error ?? "clear failed"))
            if pending { #expect(app.sessionState.pendingScheduleOccurrence?.occurrence.id == occurrence.id) }
            else { #expect(app.sessionState.activeIntent?.id == intentID) }
            _ = await app.send(.startFocus)
            #expect(app.sessionState.activeIntent?.source == .manual)
        } catch {
            await app.prepareForOrderlyShutdown()
            throw error
        }
        await app.prepareForOrderlyShutdown()
    }

    private func sundayRule(duration: TimeInterval, grace: TimeInterval) -> ScheduleRule {
        .init(id: UUID(), revision: 0, kind: .focus, weekdays: [.sunday],
            localStartTime: .init(hour: 23, minute: 50), duration: duration, enabled: true,
            startPolicy: .notify, gracePeriod: grace, timeZoneMode: .floatingLocal)
    }

    private func configuration(rule: ScheduleRule) -> GentleLoopConfiguration {
        let rules = Weekday.allCases.map {
            WorkdayRule(id: UUID(), revision: 0, weekday: $0, enabled: $0 == .sunday,
                localStartTime: .init(hour: 9, minute: 0), localEndTime: .init(hour: 0, minute: 0))
        }
        var configuration = GentleLoopConfiguration(workdayRules: rules,
            routineCadence: .recommended, scheduleRules: [rule])
        configuration.workdayCalendar = WorkdayCalendar(anchorTimeZoneIdentifier: "America/Vancouver", baselineRules: rules)
        return configuration
    }

    private func instant(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
}
