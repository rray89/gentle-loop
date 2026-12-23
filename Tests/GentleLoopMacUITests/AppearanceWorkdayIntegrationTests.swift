import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Appearance and Workday integration", .serialized)
@MainActor
struct AppearanceWorkdayIntegrationTests {
    @Test("Appearance autosaves preserve complete Workday authority and do not reconcile runtime")
    func appearancePreservesCalendar() async throws {
        let fixture = try SettingsIntegrationFixture()
        defer { fixture.remove() }
        try fixture.establishCalendar()
        let original = try fixture.configuration()
        let calendar = try #require(original.workdayCalendar)
        #expect(calendar.recurringRevisions.count == 1)
        #expect(calendar.dateSnapshots.count == 2)
        #expect(calendar.dateSnapshots.first { $0.date == fixture.tomorrow }?.revision == 2)
        let app = try fixture.makeAppStore()
        let session = app.sessionState
        let before = try fixture.repository.loadSnapshot()
        let autosave = GentleLoopSettingsAutosaveCoordinator(
            currentConfiguration: { app.configuration },
            persist: { try await app.updateConfiguration($0) }
        )

        for appearance in [GentleLoopAppearance.dark, .light, .system] {
            let prior = app.configuration
            var draft = GentleLoopConfigurationDraft(prior)
            draft.appearance = appearance
            autosave.submit(draft: draft, domain: .appearance)
            await autosave.flushAndWait()
            #expect(autosave.status == .saved)
            let saved = try fixture.configuration()
            #expect(saved == app.configuration)
            #expect(saved.appearance == appearance)
            #expect(saved.revision == prior.revision + 1)
            #expect(saved.workdayCalendar == calendar)
            #expect(saved.workdayRules == original.workdayRules)
            #expect(saved.routineCadence == original.routineCadence)
            #expect(saved.scheduleRules == original.scheduleRules)
            #expect(app.sessionState == session)
            let after = try fixture.repository.loadSnapshot()
            #expect(after.planDocuments == before.planDocuments)
            #expect(after.plannedOccurrences == before.plannedOccurrences)
            #expect(after.actualIntervals == before.actualIntervals)
            #expect(after.runtime?.session == before.runtime?.session)
        }
        try fixture.expectReopenedConfiguration(app.configuration)
    }

    @Test("One-date Workday saves preserve each appearance across revisions and reopening")
    func futureWorkdayPreservesAppearance() throws {
        for appearance in [GentleLoopAppearance.dark, .light, .system] {
            let fixture = try SettingsIntegrationFixture(appearance: appearance)
            defer { fixture.remove() }
            try fixture.establishCalendar()
            let original = try fixture.configuration()
            let originalCalendar = try #require(original.workdayCalendar)
            let otherOverride = originalCalendar.dateSnapshots.first { $0.date == fixture.friday }
            let snapshot = try fixture.service.load(for: fixture.tomorrow)
            try fixture.service.save(
                .init(isEnabled: true, startMinute: 470, endMinute: 1_440),
                replacing: snapshot
            )
            let saved = try fixture.configuration()
            let calendar = try #require(saved.workdayCalendar)
            #expect(saved.appearance == appearance)
            #expect(saved.revision == original.revision + 1)
            #expect(saved.workdayRules == original.workdayRules)
            #expect(saved.routineCadence == original.routineCadence)
            #expect(saved.breakExperience == original.breakExperience)
            #expect(calendar.anchorTimeZoneIdentifier == originalCalendar.anchorTimeZoneIdentifier)
            #expect(calendar.baselineRules == originalCalendar.baselineRules)
            #expect(calendar.recurringRevisions == originalCalendar.recurringRevisions)
            #expect(calendar.dateSnapshots.first { $0.date == fixture.friday } == otherOverride)
            #expect(calendar.dateSnapshots.first { $0.date == fixture.tomorrow }?.revision == 3)
            try fixture.expectReopenedConfiguration(saved)
        }
    }

    @Test("Recurring saves retain appearance and overrides while past dates and today's started Workday stay fixed")
    func recurringPreservesAppearanceAndHistory() async throws {
        let fixture = try SettingsIntegrationFixture(appearance: .dark)
        defer { fixture.remove() }
        try fixture.establishCalendar()
        let original = try fixture.configuration()
        let originalCalendar = try #require(original.workdayCalendar)
        let app = try fixture.makeAppStore()
        var draft = GentleLoopConfigurationDraft(original)
        for index in draft.workdays.indices { draft.workdays[index].enabled = false }
        try await app.updateConfiguration(draft.configuration())
        let saved = try fixture.configuration()
        #expect(app.configuration == saved)
        let calendar = try #require(saved.workdayCalendar)
        #expect(saved.appearance == .dark)
        #expect(saved.revision == original.revision + 1)
        #expect(calendar.anchorTimeZoneIdentifier == originalCalendar.anchorTimeZoneIdentifier)
        #expect(calendar.baselineRules == originalCalendar.baselineRules)
        #expect(calendar.dateSnapshots == originalCalendar.dateSnapshots)
        #expect(calendar.recurringRevisions.last?.effectiveFrom == fixture.tomorrow)
        #expect(try saved.workday(for: fixture.today) == original.workday(for: fixture.today))
        #expect(try saved.workday(for: fixture.yesterday) == original.workday(for: fixture.yesterday))
        #expect(try saved.workday(for: fixture.tomorrow) == original.workday(for: fixture.tomorrow))
        #expect(try saved.workday(for: fixture.friday) == original.workday(for: fixture.friday))
        #expect(try !saved.workday(for: .init(year: 2026, month: 9, day: 20)).isEnabled)
        let before = try fixture.repository.loadSnapshot()
        for (date, error) in [(fixture.yesterday, FutureWorkdayError.readOnlyDate), (fixture.today, .startFixed)] {
            #expect(throws: error) {
                try fixture.service.save(
                    .init(isEnabled: true, startMinute: 480, endMinute: 1_020),
                    replacing: fixture.service.load(for: date)
                )
            }
            #expect(try fixture.repository.loadSnapshot() == before)
        }
        try fixture.expectReopenedConfiguration(saved)
    }

    @Test("Settings Workday autosave preserves Appearance, palette, and unrelated fields")
    func recurringAutosaveDomain() async throws {
        let fixture = try SettingsIntegrationFixture(appearance: .dark)
        defer { fixture.remove() }
        try fixture.establishCalendar()
        let app = try fixture.makeAppStore()
        let original = app.configuration
        let autosave = GentleLoopSettingsAutosaveCoordinator(
            currentConfiguration: { app.configuration },
            persist: { try await app.updateConfiguration($0) }
        )
        var draft = GentleLoopConfigurationDraft(original)
        let wednesday = try #require(draft.workdays.firstIndex { $0.weekday == .wednesday })
        let sunday = try #require(draft.workdays.firstIndex { $0.weekday == .sunday })
        draft.workdays[wednesday].enabled = false
        draft.workdays[sunday].enabled = false
        autosave.submit(draft: draft, domain: .workdays)
        await autosave.flushAndWait()
        #expect(autosave.status == .saved)
        #expect(app.configuration.appearance == .dark)
        #expect(app.configuration.iconPalette == original.iconPalette)
        #expect(app.configuration.breakExperience == original.breakExperience)
        #expect(app.configuration.interruptionProtection == original.interruptionProtection)
        #expect(app.configuration.protectedApplications == original.protectedApplications)
        #expect(app.configuration.routineCadence == original.routineCadence)
        #expect(app.configuration.scheduleRules == original.scheduleRules)
        #expect(try app.configuration.workday(for: fixture.today) == original.workday(for: fixture.today))
        #expect(app.configuration.workdayCalendar?.dateSnapshots == original.workdayCalendar?.dateSnapshots)
        let sundayDate = SelectedDayPlanDate(year: 2026, month: 9, day: 20)
        #expect(try !app.configuration.workday(for: sundayDate).isEnabled)

        // Keep the original draft to exercise rule-revision rebasing, not only
        // the easy case where every caller rebuilds after each persisted write.
        draft.workdays[sunday].enabled = true
        draft.workdays[sunday].startMinute = 480
        draft.appearance = .light
        draft.iconPalette = .cool
        autosave.submit(draft: draft, domain: .workdays)
        autosave.submit(draft: draft, domain: .appearance)
        await autosave.flushAndWait()
        #expect(autosave.status == .saved)
        #expect(app.configuration.appearance == .light)
        #expect(app.configuration.iconPalette == .cool)
        #expect(try app.configuration.workday(for: sundayDate) == .init(isEnabled: true, startMinute: 480, endMinute: 1_020))
        #expect(try app.configuration.workday(for: fixture.today) == original.workday(for: fixture.today))
        #expect(app.configuration.workdayCalendar?.dateSnapshots == original.workdayCalendar?.dateSnapshots)
        #expect(app.configuration.workdayCalendar?.recurringRevisions.last?.effectiveFrom == fixture.tomorrow)
        try fixture.expectReopenedConfiguration(app.configuration)
    }

    @Test("Settings names blocked dated plans and saves the corrected Workday values on retry")
    func recurringAutosaveConflicts() async throws {
        let fixture = try SettingsIntegrationFixture(appearance: .dark)
        defer { fixture.remove() }
        let app = try fixture.makeAppStore()
        let before = try fixture.repository.loadSnapshot()
        let autosave = GentleLoopSettingsAutosaveCoordinator(
            currentConfiguration: { app.configuration },
            persist: { try await app.updateConfiguration($0) }
        )
        var draft = GentleLoopConfigurationDraft(app.configuration)
        let thursday = try #require(draft.workdays.firstIndex { $0.weekday == .thursday })
        draft.workdays[thursday].enabled = false
        autosave.submit(draft: draft, domain: .workdays)
        await autosave.flushAndWait()
        #expect(autosave.status == .error("settings.error.workday_conflicts"))
        #expect(autosave.failedDomains == [.workdays])
        let conflict = try #require(autosave.workdayConflicts.first)
        #expect(conflict.date == fixture.tomorrow)
        #expect(conflict.blocks.first?.note == "Integration fixture")
        #expect(conflict.blocks.first?.startMinute == 570)
        #expect(conflict.blocks.first?.endMinute == 600)
        #expect(try fixture.repository.loadSnapshot() == before)
        draft.workdays[thursday].enabled = true
        draft.workdays[thursday].endMinute = 600
        autosave.submit(draft: draft, domain: .workdays)
        await autosave.flushAndWait()
        #expect(autosave.status == .saved)
        #expect(autosave.workdayConflicts.isEmpty)
        #expect(app.configuration.appearance == .dark)
        #expect(try app.configuration.workday(for: fixture.tomorrow).endMinute == 600)
        #expect(try app.configuration.workday(for: fixture.today).endMinute == 1_080)
        #expect(try fixture.repository.loadSnapshot().planDocuments == before.planDocuments)
    }

    @Test("An in-flight Workday save cannot erase a rapid revert, including Settings reconciliation", arguments: [false, true])
    func recurringAutosaveRetainsRapidRevert(reconcileSettings: Bool) async throws {
        let fixture = try SettingsIntegrationFixture()
        defer { fixture.remove() }
        let initial = try fixture.configuration()
        var current = initial
        var base = initial
        var draft = GentleLoopConfigurationDraft(initial)
        let monday = try #require(draft.workdays.firstIndex { $0.weekday == .monday })
        let originalEnd = draft.workdays[monday].endMinute
        var writes: [GentleLoopConfiguration] = []
        var resumeFirstWrite: CheckedContinuation<Void, Never>?
        var reconciledEnds: [Int] = []
        var autosave: GentleLoopSettingsAutosaveCoordinator!
        defer { autosave = nil }
        autosave = GentleLoopSettingsAutosaveCoordinator(
            currentConfiguration: { current },
            persist: { candidate in
                writes.append(candidate)
                if writes.count == 1 {
                    await withCheckedContinuation { resumeFirstWrite = $0 }
                }
                try fixture.store.save(candidate)
                current = try fixture.configuration()
                if reconcileSettings {
                    // Match Settings' store callback and subsequent draft observer.
                    draft = autosave.rebasingSettingsDraft(draft, from: base, onto: current)
                    base = current
                    reconciledEnds.append(draft.workdays[monday].endMinute)
                    autosave.submit(draft: draft, domain: .workdays)
                    autosave.flush()
                }
            }
        )
        draft.workdays[monday].endMinute = originalEnd - 60
        autosave.submit(draft: draft, domain: .workdays)
        autosave.flush()
        for _ in 0 ..< 1_000 where resumeFirstWrite == nil { await Task.yield() }
        let resume = try #require(resumeFirstWrite)
        draft.workdays[monday].endMinute = originalEnd
        autosave.submit(draft: draft, domain: .workdays)
        autosave.flush()
        resume.resume()
        await autosave.waitUntilIdle()

        #expect(autosave.status == .saved)
        #expect(writes.count == 2)
        #expect(current.workdayRules[monday].localEndTime == initial.workdayRules[monday].localEndTime)
        #expect(current.workdayRules[monday].revision == initial.workdayRules[monday].revision + 2)
        #expect(current.workdayRules[monday].id == initial.workdayRules[monday].id)
        #expect(current.appearance == initial.appearance)
        #expect(current.iconPalette == initial.iconPalette)
        #expect(current.breakExperience == initial.breakExperience)
        #expect(draft.workdays[monday].endMinute == originalEnd)
        #expect(reconciledEnds.allSatisfy { $0 == originalEnd })
        try fixture.expectReopenedConfiguration(current)
    }

    @Test("A debounced second weekday releases acknowledged rows but retains newer and reverted intent", arguments: ["acknowledged", "newer", "reverted"], [false, true])
    func recurringAutosaveReleasesAcknowledgedRows(intent: String, coalescedCallback: Bool) async throws {
        let fixture = try SettingsIntegrationFixture()
        defer { fixture.remove() }
        try fixture.establishCalendar()
        let initial = try fixture.configuration()
        var current = initial
        var base = initial
        var draft = GentleLoopConfigurationDraft(initial)
        let monday = try #require(draft.workdays.firstIndex { $0.weekday == .monday })
        let tuesday = try #require(draft.workdays.firstIndex { $0.weekday == .tuesday })
        let originalEnd = draft.workdays[monday].endMinute
        let firstEnd = originalEnd - 60
        let intendedEnd = intent == "reverted" ? originalEnd : intent == "newer" ? originalEnd - 120 : firstEnd
        var resumeFirstWrite: CheckedContinuation<Void, Never>?
        var firstWriteCompleted = false
        var writes = 0
        var autosave: GentleLoopSettingsAutosaveCoordinator!
        defer { autosave = nil }
        autosave = GentleLoopSettingsAutosaveCoordinator(
            // Hold the normal debounce path until the explicit final drain.
            debounceDuration: .seconds(60),
            currentConfiguration: { current },
            persist: { candidate in
                writes += 1
                if writes == 1 {
                    await withCheckedContinuation { resumeFirstWrite = $0 }
                }
                try fixture.store.save(candidate)
                current = try fixture.configuration()
                if writes != 1 || !coalescedCallback {
                    draft = autosave.rebasingSettingsDraft(draft, from: base, onto: current)
                    base = current
                }
                if writes == 1 {
                    // Settings submits after its store callback, without flushing.
                    if !coalescedCallback { autosave.submit(draft: draft, domain: .workdays) }
                    firstWriteCompleted = true
                }
            }
        )
        draft.workdays[monday].endMinute = firstEnd
        autosave.submit(draft: draft, domain: .workdays)
        autosave.flush()
        for _ in 0 ..< 1_000 where resumeFirstWrite == nil { await Task.yield() }
        let resume = try #require(resumeFirstWrite)
        draft.workdays[monday].endMinute = intendedEnd
        draft.workdays[tuesday].startMinute = 480
        autosave.submit(draft: draft, domain: .workdays)
        resume.resume()
        for _ in 0 ..< 1_000 where !firstWriteCompleted { await Task.yield() }
        #expect(firstWriteCompleted)
        #expect(writes == 1)

        // Monday's first value is saved while Tuesday remains debounced.
        var external = GentleLoopConfigurationDraft(current)
        external.workdays[monday].endMinute = originalEnd - 180
        external.appearance = .dark
        try fixture.store.save(external.configuration())
        current = try fixture.configuration()
        let externallySaved = current
        draft = autosave.rebasingSettingsDraft(draft, from: base, onto: current)
        base = current
        autosave.submit(draft: draft, domain: .workdays)
        autosave.submit(draft: draft, domain: .appearance)
        let expectedEnd = intent == "acknowledged" ? originalEnd - 180 : intendedEnd
        #expect(draft.workdays[monday].endMinute == expectedEnd)
        #expect(draft.workdays[tuesday].startMinute == 480)
        await autosave.flushAndWait()

        #expect(autosave.status == .saved)
        #expect(writes == 2)
        #expect(current.workdayRules[monday].localEndTime == .init(hour: expectedEnd / 60, minute: expectedEnd % 60))
        #expect(current.workdayRules[monday].revision == externallySaved.workdayRules[monday].revision + (intent == "acknowledged" ? 0 : 1))
        #expect(current.workdayRules[tuesday].localStartTime == .init(hour: 8, minute: 0))
        #expect(current.workdayRules.map(\.id) == initial.workdayRules.map(\.id))
        #expect(current.appearance == .dark)
        #expect(current.iconPalette == initial.iconPalette)
        #expect(current.breakExperience == initial.breakExperience)
        #expect(current.workdayCalendar?.dateSnapshots == initial.workdayCalendar?.dateSnapshots)
        try fixture.expectReopenedConfiguration(current)
    }

    @Test("Appearance conflict retry rebases onto a newly saved Workday override")
    func appearanceRetryPreservesConcurrentWorkday() async throws {
        let fixture = try SettingsIntegrationFixture()
        defer { fixture.remove() }
        try fixture.establishCalendar()
        var current = try fixture.configuration()
        let base = current
        var attempts = 0
        var externallySaved: GentleLoopConfiguration?
        let autosave = GentleLoopSettingsAutosaveCoordinator(
            currentConfiguration: { current },
            persist: { candidate in
                attempts += 1
                if attempts == 1 {
                    try fixture.service.save(
                        .init(isEnabled: true, startMinute: 460, endMinute: 1_100),
                        replacing: fixture.service.load(for: fixture.tomorrow)
                    )
                    current = try fixture.configuration()
                    externallySaved = current
                    throw GentleLoopConfigurationApplicationError.conflict
                }
                try fixture.store.save(candidate)
                current = try fixture.configuration()
            }
        )
        var draft = GentleLoopConfigurationDraft(base)
        draft.appearance = .light
        autosave.submit(draft: draft, domain: .appearance)
        await autosave.flushAndWait()
        let external = try #require(externallySaved)
        #expect(attempts == 2)
        #expect(autosave.status == .saved)
        #expect(current.appearance == .light)
        #expect(current.workdayCalendar == external.workdayCalendar)
        #expect(current.revision == external.revision + 1)
        #expect(try current == fixture.configuration())
    }

    @Test("Appearance changes invalidate a stale Workday editor; reload preserves the choice")
    func workdayReloadAfterAppearanceChange() throws {
        let fixture = try SettingsIntegrationFixture()
        defer { fixture.remove() }
        try fixture.establishCalendar()
        let editor = FutureWorkdayEditor(
            service: fixture.service,
            snapshot: try fixture.service.load(for: fixture.tomorrow),
            now: fixture.now
        )
        editor.draft.start = .init(minute: 470)
        var draft = GentleLoopConfigurationDraft(try fixture.configuration())
        draft.appearance = .dark
        try fixture.store.save(draft.configuration())
        let before = try fixture.repository.loadSnapshot()
        #expect(!editor.save())
        #expect(editor.requiresReload)
        #expect(try fixture.repository.loadSnapshot() == before)
        editor.reload()
        #expect(editor.draft.start.minute == 470)
        #expect(editor.canSave)
        #expect(editor.save())
        #expect(try fixture.configuration().appearance == .dark)
        #expect(try fixture.configuration().workday(for: fixture.tomorrow).startMinute == 470)
    }

    @Test("Schedule and Settings draft rebasing retain both fields in either save order")
    func draftRebasingPreservesCalendarAndAppearance() throws {
        let fixture = try SettingsIntegrationFixture()
        defer { fixture.remove() }
        try fixture.establishCalendar()
        let base = try fixture.configuration()
        var appearanceDraft = GentleLoopConfigurationDraft(base)
        appearanceDraft.appearance = .dark
        var recurringDraft = GentleLoopConfigurationDraft(base)
        recurringDraft.workdays[0].startMinute += 10
        let recurringSaved = try recurringDraft.configuration().applyingRecurringChange(
            from: base, at: fixture.now, timeZone: fixture.zone
        )
        let appearanceAfter = try appearanceDraft.rebasingCadenceEdits(
            from: base, onto: recurringSaved
        ).configuration()
        #expect(appearanceAfter.appearance == .dark)
        #expect(appearanceAfter.workdayCalendar == recurringSaved.workdayCalendar)
        #expect(appearanceAfter.workdayRules == recurringSaved.workdayRules)

        let appearanceSaved = try appearanceDraft.configuration()
        let recurringAfter = try recurringDraft.rebasingScheduleEdits(
            from: base, onto: appearanceSaved
        ).configuration().applyingRecurringChange(
            from: appearanceSaved, at: fixture.now, timeZone: fixture.zone
        )
        #expect(recurringAfter == appearanceAfter)
    }

    @Test("Old schema payloads without either field start without rewriting or establishing authority")
    func legacyStartupPreservesBytes() throws {
        for schema in 1...GentleLoopConfiguration.currentSchemaVersion {
            let fixture = try SettingsIntegrationFixture()
            defer { fixture.remove() }
            var object = try #require(JSONSerialization.jsonObject(
                with: JSONEncoder().encode(fixture.configuration())
            ) as? [String: Any])
            object["schemaVersion"] = schema
            object.removeValue(forKey: "appearance")
            object.removeValue(forKey: "workdayCalendar")
            let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            try fixture.repository.updateConfiguration(bytes) { _, _ in }
            let bootstrap = try fixture.bootstrap()
            let loaded = bootstrap.store.configuration
            #expect(loaded.appearance == .system)
            #expect(loaded.workdayCalendar == nil)
            #expect(loaded.revision == 0)
            #expect(try fixture.repository.loadSnapshot().runtime?.configuration == bytes)
            var appearanceDraft = GentleLoopConfigurationDraft(loaded)
            appearanceDraft.appearance = .dark
            try fixture.store.save(appearanceDraft.configuration())
            #expect(try fixture.configuration().workdayCalendar == nil)
            #expect(try fixture.configuration().appearance == .dark)
        }
    }

    @Test("Startup preserves an existing calendar and appearance with a different device time zone")
    func combinedStartupPreservesBytes() throws {
        let fixture = try SettingsIntegrationFixture(appearance: .light)
        defer { fixture.remove() }
        try fixture.establishCalendar()
        let expected = try fixture.configuration()
        let bytes = try fixture.repository.loadSnapshot().runtime?.configuration
        let bootstrap = try fixture.bootstrap(timeZone: TimeZone(identifier: "Asia/Tokyo")!)
        #expect(bootstrap.store.configuration == expected)
        #expect(bootstrap.store.configuration.appearance == .light)
        #expect(bootstrap.store.selectedPlanTimeZone == fixture.zone)
        #expect(try fixture.repository.loadSnapshot().runtime?.configuration == bytes)
    }

    @Test("Either additive field can be absent without resetting the other")
    func independentlyMissingFields() throws {
        let fixture = try SettingsIntegrationFixture(appearance: .dark)
        defer { fixture.remove() }
        try fixture.establishCalendar()
        let original = try fixture.configuration()
        let complete = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(original)
        ) as? [String: Any])
        for missingKey in ["appearance", "workdayCalendar"] {
            var object = complete
            object.removeValue(forKey: missingKey)
            let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            try fixture.repository.updateConfiguration(bytes) { _, _ in }
            let bootstrap = try fixture.bootstrap()
            let loaded = bootstrap.store.configuration
            #expect(loaded.appearance == (missingKey == "appearance" ? .system : .dark))
            #expect(loaded.workdayCalendar == (missingKey == "workdayCalendar" ? nil : original.workdayCalendar))
            #expect(loaded.revision == original.revision)
            #expect(loaded.workdayRules == original.workdayRules)
            #expect(try fixture.repository.loadSnapshot().runtime?.configuration == bytes)
        }
    }
}

@MainActor
private struct SettingsIntegrationFixture {
    let root = FileManager.default.temporaryDirectory.appending(path: "gentle-loop-settings-integration-\(UUID())")
    let now = ISO8601DateFormatter().date(from: "2026-09-16T17:00:00Z")!
    let zone = TimeZone(identifier: "America/Vancouver")!
    let yesterday = SelectedDayPlanDate(year: 2026, month: 9, day: 15)
    let today = SelectedDayPlanDate(year: 2026, month: 9, day: 16)
    let tomorrow = SelectedDayPlanDate(year: 2026, month: 9, day: 17)
    let friday = SelectedDayPlanDate(year: 2026, month: 9, day: 18)
    let repository: CoreDataM3DataRepository

    var storeURL: URL { root.appending(path: M3DataBootstrap.storeFilename) }
    var store: M3GentleLoopConfigurationStore {
        .init(repository: repository, observationClock: { now }, timeZone: zone)
    }
    var service: FutureWorkdayService {
        .init(repository: repository, clock: { now }, timeZone: zone)
    }

    init(appearance: GentleLoopAppearance = .system) throws {
        repository = try CoreDataM3DataRepository.open(storeURL: root.appending(path: M3DataBootstrap.storeFilename))
        var configuration = GentleLoopConfiguration(
            workdayRules: Weekday.allCases.map {
                .init(id: UUID(), revision: 0, weekday: $0, enabled: true,
                      localStartTime: .init(hour: 9, minute: 0), localEndTime: .init(hour: 18, minute: 0))
            },
            routineCadence: .recommended, scheduleRules: [], appearance: appearance
        )
        configuration.breakExperience.soundEnabled = true
        let identity = UUID()
        try repository.install(.init(
            plannedOccurrences: [], actualIntervals: [],
            runtime: .init(deviceID: identity, configuration: try JSONEncoder().encode(configuration),
                           session: nil, onboarding: nil, activeExecutionID: nil),
            quarantine: [], deviceIdentities: [.init(deviceID: identity, createdAt: now)]
        ))
        // Existing pre-calendar plans are input to the calendar-establishment tests.
        // Seed their legacy projection without invoking modern plan authoring.
        let plans = [today, tomorrow].map { date in
            SelectedDayPlan(date: date, revision: 1, blocks: [
                .init(id: UUID(), kind: .focus, startMinute: 570, endMinute: 600, note: "Integration fixture")])
        }
        let before = try repository.loadSnapshot()
        try repository.install(.init(plannedOccurrences: plans.flatMap { plan in
            try plan.blocks.map { block in
                M3PlannedOccurrence(occurrenceID: block.id, dateKey: plan.date.storageKey, planRevision: 1, kind: .focus,
                    startsAt: try SelectedDayPlanTime.instant(on: plan.date, minute: block.startMinute, in: zone),
                    endsAt: try SelectedDayPlanTime.instant(on: plan.date, minute: block.endMinute, in: zone),
                    anchorTimeZoneIdentifier: zone.identifier)
            }
        }, actualIntervals: [], runtime: before.runtime, quarantine: [],
            planDocuments: plans.map { .init(dateKey: $0.date.storageKey, payload: try JSONEncoder().encode($0)) },
            deviceIdentities: before.deviceIdentities))
    }

    func establishCalendar() throws {
        for (date, start) in [(tomorrow, 500), (tomorrow, 490), (friday, 480)] {
            try service.save(.init(isEnabled: true, startMinute: start, endMinute: 1_100),
                             replacing: service.load(for: date))
        }
        var draft = GentleLoopConfigurationDraft(try configuration())
        for index in draft.workdays.indices { draft.workdays[index].endMinute = 1_020 }
        try store.save(draft.configuration())
    }

    func configuration() throws -> GentleLoopConfiguration { try #require(try store.load()) }

    func makeAppStore(
        configurationStore: (any GentleLoopConfigurationStoring)? = nil
    ) throws -> GentleLoopAppStore {
        let scope = UUID()
        return GentleLoopAppStore(
            sessionState: .init(activeIntent: nil, automation: .running, completedIntents: [],
                                routineCompletedFocusCount: 0, commandResultsByID: [:]),
            timeline: try TodayTimelineSeedFactory.empty(at: now, timeZone: zone),
            timeZone: zone,
            clock: { .init(wallTime: now, continuousTime: .init(scopeID: scope, seconds: 1_000)) },
            configuration: try configuration(), configurationStore: configurationStore ?? store,
            m3Repository: repository,
            makeID: UUID.init
        )
    }

    func bootstrap(timeZone: TimeZone? = nil) throws -> AppBootstrap {
        let scope = UUID()
        return try AppBootstrap.make(
            configuration: .live,
            liveClock: { .init(wallTime: now, continuousTime: .init(scopeID: scope, seconds: 1_000)) },
            liveTimeZone: timeZone ?? zone, liveDataStoreURL: root,
            liveLaunchAtLoginManager: VolatileLaunchAtLoginManager(), makeID: UUID.init
        )
    }

    func expectReopenedConfiguration(_ expected: GentleLoopConfiguration) throws {
        try repository.shutdown()
        let reopened = try CoreDataM3DataRepository.open(storeURL: storeURL)
        defer { try? reopened.shutdown() }
        #expect(try M3GentleLoopConfigurationStore(repository: reopened).load() == expected)
        #expect(try reopened.loadStoreMetadata().schemaVersion == 2)
    }

    func remove() {
        try? repository.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
}

// MARK: - Committed configuration adoption

extension AppearanceWorkdayIntegrationTests {
    @Test("A committed appearance save survives a failed read-back without runtime work, and the same instance saves again")
    func committedAppearanceSurvivesReadFailure() async throws {
        let fixture = try SettingsIntegrationFixture()
        defer { fixture.remove() }
        let unreadable = UnreadableAfterCommitStore(fixture.store)
        let app = try fixture.makeAppStore(configurationStore: unreadable)
        let session = app.sessionState
        let before = try fixture.repository.loadSnapshot()
        let original = app.configuration

        var draft = GentleLoopConfigurationDraft(original)
        draft.appearance = .dark
        try await app.updateConfiguration(draft.configuration())
        #expect(unreadable.hasCommitted)
        #expect(throws: CocoaError.self) { try unreadable.load() }
        let saved = try fixture.configuration()
        #expect(app.configuration == saved)
        #expect(saved.appearance == .dark)
        #expect(saved.revision == original.revision + 1)
        #expect(app.sessionState == session)
        #expect(try fixture.repository.loadSnapshot().runtime?.session == before.runtime?.session)

        var next = GentleLoopConfigurationDraft(app.configuration)
        next.appearance = .light
        try await app.updateConfiguration(next.configuration())
        #expect(try fixture.configuration() == app.configuration)
        #expect(app.configuration.appearance == .light)
        #expect(app.configuration.revision == original.revision + 2)
        #expect(app.sessionState == session)
    }

    @Test("A committed recurring Workday save adopts the derived calendar despite a failed read-back")
    func committedWorkdayCalendarSurvivesReadFailure() async throws {
        let fixture = try SettingsIntegrationFixture()
        defer { fixture.remove() }
        let original = try fixture.configuration()
        #expect(original.workdayCalendar == nil)
        let app = try fixture.makeAppStore(configurationStore: UnreadableAfterCommitStore(fixture.store))

        var draft = GentleLoopConfigurationDraft(original)
        for index in draft.workdays.indices { draft.workdays[index].endMinute = 1_020 }
        try await app.updateConfiguration(draft.configuration())
        let saved = try fixture.configuration()
        let calendar = try #require(saved.workdayCalendar)
        #expect(app.configuration == saved)
        #expect(app.configuration.workdayCalendar == calendar)
        #expect(calendar.recurringRevisions.last?.effectiveFrom == fixture.tomorrow)

        var next = GentleLoopConfigurationDraft(app.configuration)
        next.appearance = .dark
        try await app.updateConfiguration(next.configuration())
        #expect(try fixture.configuration() == app.configuration)
        #expect(app.configuration.workdayCalendar == calendar)
        #expect(app.configuration.revision == original.revision + 2)
    }

    @Test("Each configuration backend returns exactly the value a later read observes")
    func committedValueMatchesEachBackend() throws {
        let fixture = try SettingsIntegrationFixture()
        defer { fixture.remove() }
        var recurring = GentleLoopConfigurationDraft(try fixture.configuration())
        recurring.workdays[0].startMinute += 10
        let m3Committed = try fixture.store.saveCommitted(recurring.configuration())
        #expect(m3Committed.workdayCalendar != nil)
        #expect(try fixture.configuration() == m3Committed)

        let fileStore = FileGentleLoopConfigurationStore(url: fixture.root.appending(path: "file-backend/configuration.json"))
        var appearance = GentleLoopConfigurationDraft(try fixture.configuration())
        appearance.appearance = .light
        let fileCommitted = try fileStore.saveCommitted(appearance.configuration())
        #expect(try fileStore.load() == fileCommitted)
    }

    @Test("A real write failure leaves the cached revision current, so the same draft saves after recovery")
    func failedWriteKeepsCachedRevision() async throws {
        let fixture = try SettingsIntegrationFixture()
        defer { fixture.remove() }
        let flaky = UnreadableAfterCommitStore(fixture.store, failingCommits: 1)
        let app = try fixture.makeAppStore(configurationStore: flaky)
        let original = app.configuration
        var draft = GentleLoopConfigurationDraft(original)
        draft.appearance = .dark
        let candidate = try draft.configuration()

        await #expect(throws: CocoaError.self) { try await app.updateConfiguration(candidate) }
        #expect(app.configuration == original)
        #expect(try fixture.configuration() == original)

        try await app.updateConfiguration(candidate)
        #expect(try fixture.configuration() == app.configuration)
        #expect(app.configuration.appearance == .dark)
    }

    @Test("A competing writer still makes this instance stale; nothing is overwritten")
    func competingWriterStaysStale() async throws {
        let fixture = try SettingsIntegrationFixture()
        defer { fixture.remove() }
        let app = try fixture.makeAppStore()
        let original = app.configuration
        var external = GentleLoopConfigurationDraft(original)
        external.appearance = .light
        try fixture.store.save(external.configuration())
        let externallySaved = try fixture.configuration()

        var local = GentleLoopConfigurationDraft(original)
        local.appearance = .dark
        await #expect(throws: GentleLoopConfigurationStoreError.staleRevision) {
            try await app.updateConfiguration(local.configuration())
        }
        #expect(app.configuration == original)
        #expect(try fixture.configuration() == externallySaved)
    }

    @Test("The file configuration backend adopts its committed value without a read-back")
    func fileBackendSurvivesReadFailure() async throws {
        let fixture = try SettingsIntegrationFixture()
        defer { fixture.remove() }
        let fileStore = FileGentleLoopConfigurationStore(url: fixture.root.appending(path: "file-backend/configuration.json"))
        try fileStore.save(try fixture.configuration())
        let initial = try #require(try fileStore.load())
        let scope = UUID()
        let app = GentleLoopAppStore(
            sessionState: .init(activeIntent: nil, automation: .running, completedIntents: [],
                                routineCompletedFocusCount: 0, commandResultsByID: [:]),
            timeline: try TodayTimelineSeedFactory.empty(at: fixture.now, timeZone: fixture.zone),
            timeZone: fixture.zone,
            clock: { .init(wallTime: fixture.now, continuousTime: .init(scopeID: scope, seconds: 1_000)) },
            configuration: initial, configurationStore: UnreadableAfterCommitStore(fileStore),
            makeID: UUID.init
        )
        var draft = GentleLoopConfigurationDraft(initial)
        draft.appearance = .dark
        try await app.updateConfiguration(draft.configuration())
        #expect(try fileStore.load() == app.configuration)
        var next = GentleLoopConfigurationDraft(app.configuration)
        next.appearance = .light
        try await app.updateConfiguration(next.configuration())
        #expect(try fileStore.load() == app.configuration)
        #expect(app.configuration.revision == initial.revision + 2)
    }
}

/// Commits through the real backend, then refuses every later read, the way a
/// store can become briefly unreadable right after a successful transaction.
private final class UnreadableAfterCommitStore: GentleLoopConfigurationStoring, @unchecked Sendable {
    private let base: any GentleLoopConfigurationStoring
    private let lock = NSLock()
    private var committed = false
    private var remainingCommitFailures: Int

    init(_ base: any GentleLoopConfigurationStoring, failingCommits: Int = 0) {
        self.base = base
        remainingCommitFailures = failingCommits
    }

    var hasCommitted: Bool { lock.withLock { committed } }

    func load() throws -> GentleLoopConfiguration? {
        if hasCommitted { throw CocoaError(.fileReadUnknown) }
        return try base.load()
    }

    func save(_ configuration: GentleLoopConfiguration) throws {
        _ = try saveCommitted(configuration)
    }

    func saveCommitted(_ configuration: GentleLoopConfiguration) throws -> GentleLoopConfiguration {
        let fails = lock.withLock {
            guard remainingCommitFailures > 0 else { return false }
            remainingCommitFailures -= 1
            return true
        }
        if fails { throw CocoaError(.fileWriteUnknown) }
        let result = try base.saveCommitted(configuration)
        lock.withLock { committed = true }
        return result
    }
}

// MARK: - Schedule Workday hand-off to Settings

extension AppearanceWorkdayIntegrationTests {
    @Test("A Schedule Workday save reaches Settings through a failed reload, and the next Settings save keeps it")
    func workdaySheetCommitSurvivesFailedReload() async throws {
        let fixture = try SettingsIntegrationFixture()
        defer { fixture.remove() }
        let flaky = NextReadFailingStore(fixture.store)
        let app = try fixture.makeAppStore(configurationStore: flaky)
        let original = app.configuration

        let committed = try saveWorkday(fixture, start: 520)
        let durable = try fixture.configuration()
        #expect(committed == durable)
        #expect(durable.revision == original.revision + 1)
        #expect(try durable.workday(for: fixture.tomorrow).startMinute == 520)

        // The Today window's own hand-off sequence, with its reload failing.
        flaky.failNextLoad()
        await TodayWindowView.deliverWorkdayCommit(
            committed,
            adopt: { _ = await app.adoptCommittedWorkdayConfiguration($0) },
            reload: { try await app.reloadConfigurationFromPersistence() }
        )
        #expect(app.configuration == durable)
        #expect(try flaky.load() == durable, "the hand-off's reload consumed the one failure")

        var settings = GentleLoopConfigurationDraft(app.configuration)
        settings.appearance = .dark
        try await app.updateConfiguration(settings.configuration())
        let saved = try fixture.configuration()
        #expect(saved == app.configuration)
        #expect(saved.revision == durable.revision + 1)
        #expect(saved.appearance == .dark)
        #expect(saved.workdayCalendar == durable.workdayCalendar)
        #expect(try saved.workday(for: fixture.tomorrow).startMinute == 520)
    }

    @Test("Adoption is order-independent: after a failed or healthy reload, superseded results are ignored, real conflicts remain")
    func workdaySheetCommitOrdering() async throws {
        let fixture = try SettingsIntegrationFixture()
        defer { fixture.remove() }
        let flaky = NextReadFailingStore(fixture.store)
        let app = try fixture.makeAppStore(configurationStore: flaky)

        // A reload that fails before the result arrives cannot block it.
        let first = try saveWorkday(fixture, start: 520)
        flaky.failNextLoad()
        await #expect(throws: CocoaError.self) { try await app.reloadConfigurationFromPersistence() }
        #expect(await app.adoptCommittedWorkdayConfiguration(first))
        #expect(app.configuration == first)

        // A healthy reload that lands first leaves the result nothing to do.
        let reloadedFirst = try saveWorkday(fixture, start: 515)
        try await app.reloadConfigurationFromPersistence()
        #expect(app.configuration == reloadedFirst)
        #expect(await app.adoptCommittedWorkdayConfiguration(reloadedFirst) == false)
        #expect(app.configuration == reloadedFirst)

        // Superseded results, then a later Settings save: ignored, never
        // rolled back, and nothing is written.
        #expect(await app.adoptCommittedWorkdayConfiguration(first) == false)
        var settings = GentleLoopConfigurationDraft(app.configuration)
        settings.appearance = .dark
        try await app.updateConfiguration(settings.configuration())
        let newer = app.configuration
        #expect(await app.adoptCommittedWorkdayConfiguration(first) == false)
        #expect(app.configuration == newer)
        #expect(try fixture.configuration() == newer)

        // Adoption does not mask another writer: the next local save is stale.
        let second = try saveWorkday(fixture, start: 510)
        #expect(await app.adoptCommittedWorkdayConfiguration(second))
        var external = GentleLoopConfigurationDraft(second)
        external.appearance = .light
        try fixture.store.save(external.configuration())
        let externallySaved = try fixture.configuration()
        var local = GentleLoopConfigurationDraft(app.configuration)
        local.appearance = .system
        await #expect(throws: GentleLoopConfigurationStoreError.staleRevision) {
            try await app.updateConfiguration(local.configuration())
        }
        #expect(app.configuration == second)
        #expect(try fixture.configuration() == externallySaved)
    }

    @Test("Production wiring hands Workday commits and rebuilt plan authority to their consumers")
    func productionWiringHandsOffCommitsAndAuthority() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appending(path: path), encoding: .utf8)
        }
        let ui = "Apps/GentleLoopMac/Sources/GentleLoopMacUI/"
        let schedule = try source(ui + "Views/CurrentWeekScheduleView.swift")
        let start = try #require(schedule.range(of: "private func saveWorkday()"))
        let end = try #require(schedule.range(of: "private func closeEditor()", range: start.upperBound..<schedule.endIndex))
        let saveWorkday = schedule[start.upperBound..<end.lowerBound]
        // A committed Workday goes to one owner in place of the plain notice.
        let handOff = try #require(saveWorkday.range(of: "onWorkdayCommitted(committed)"))
        let fallback = try #require(saveWorkday.range(of: "} else {"))
        let planChanged = try #require(saveWorkday.range(of: "onPlanChanged()"))
        #expect(handOff.lowerBound < fallback.lowerBound && fallback.lowerBound < planChanged.lowerBound)

        let today = try source(ui + "Views/TodayWindowView.swift")
        let owner = try #require(today.range(of: "onWorkdayCommitted: { committed in"))
        let sequence = try #require(today.range(of: "await Self.deliverWorkdayCommit(", range: owner.upperBound..<today.endIndex))
        let ownerEnd = try #require(today.range(of: "inspectorSession: scheduleInspector", range: owner.upperBound..<today.endIndex))
        #expect(sequence.lowerBound < ownerEnd.lowerBound)
        #expect(today[owner.upperBound..<ownerEnd.lowerBound].components(separatedBy: "Task {").count == 2,
                "one task carries the whole hand-off")
        let app = try source("Apps/GentleLoopMac/App/GentleLoopApp.swift")
        #expect(app.contains("_ = await store.adoptCommittedWorkdayConfiguration(committed)"))
        #expect(app.contains("bootstrap.store.registerHistoryReminder(reminder)"))
        #expect(try source(ui + "Stores/GentleLoopAppStore.swift")
            .contains("reminder?.follow(planAuthorityOf: self)"))
        #expect(try source(ui + "Support/AppBootstrap.swift")
            .contains("planCommandServiceFactory: planCommandServiceFactory"))
    }

    @Test("Production wiring re-resolves plan authority before Schedule reads and hands one zone to grid, writer and reminder")
    func productionWiringRefreshesPlanAuthority() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appending(path: path), encoding: .utf8)
        }
        let ui = "Apps/GentleLoopMac/Sources/GentleLoopMacUI/"
        let schedule = try source(ui + "Views/CurrentWeekScheduleView.swift")
        let reload = try #require(schedule.range(of: "private func reload(at date: Date) -> Bool {"))
        let firstRead = try #require(schedule.range(of: "Self.loadState(", range: reload.upperBound..<schedule.endIndex))
        let refresh = try #require(schedule.range(of: "if refreshPlanAuthority?() == true { return false }",
                                                  range: reload.upperBound..<schedule.endIndex))
        #expect(refresh.lowerBound < firstRead.lowerBound, "authority is resolved before the week is read")
        #expect(schedule.contains("guard reload(at: instant), let state"), "a superseded authority opens no Inspector")

        let today = try source(ui + "Views/TodayWindowView.swift")
        #expect(today.contains("planTimeZone: planTimeZone, fallback: state.status.timeZoneIdentifier"))
        #expect(today.contains("refreshPlanAuthority: refreshPlanAuthority,"))
        let app = try source("Apps/GentleLoopMac/App/GentleLoopApp.swift")
        #expect(app.contains("planTimeZone: store.planTimeZoneResolution?.displayTimeZone"))
        #expect(app.contains("refreshPlanAuthority: { store.refreshPlanAuthority() }"))
        let bootstrap = try source(ui + "Support/AppBootstrap.swift")
        #expect(bootstrap.contains("planTimeZoneResolution: launchPlanTimeZones"))
        #expect(bootstrap.contains("fallbackTimeZone: timeZone"))
        #expect(try source(ui + "Support/LocalPlanCommandEnvironment.swift")
            .contains("observationClock: now, fallbackTimeZone: timeZone"))
    }

    /// Saves one Workday through the real Schedule sheet editor and returns
    /// the configuration that save committed.
    private func saveWorkday(_ fixture: SettingsIntegrationFixture, start: Int) throws -> GentleLoopConfiguration {
        let editor = FutureWorkdayEditor(
            service: fixture.service, snapshot: try fixture.service.load(for: fixture.tomorrow), now: fixture.now
        )
        editor.draft.start = .init(minute: start)
        try #require(editor.save())
        return try #require(editor.committedConfiguration)
    }
}

/// Delegates to the real backend but refuses the next read once armed, the
/// way a store can be briefly unreadable right after another path's commit.
private final class NextReadFailingStore: GentleLoopConfigurationStoring, @unchecked Sendable {
    private let base: any GentleLoopConfigurationStoring
    private let lock = NSLock()
    private var failsNextLoad = false

    init(_ base: any GentleLoopConfigurationStoring) { self.base = base }

    func failNextLoad() { lock.withLock { failsNextLoad = true } }

    func load() throws -> GentleLoopConfiguration? {
        let fails = lock.withLock { () -> Bool in
            defer { failsNextLoad = false }
            return failsNextLoad
        }
        if fails { throw CocoaError(.fileReadUnknown) }
        return try base.load()
    }

    func save(_ configuration: GentleLoopConfiguration) throws { try base.save(configuration) }

    func saveCommitted(_ configuration: GentleLoopConfiguration) throws -> GentleLoopConfiguration {
        try base.saveCommitted(configuration)
    }
}
