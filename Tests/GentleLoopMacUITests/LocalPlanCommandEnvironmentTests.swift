import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("Local plan CLI environment")
struct LocalPlanCommandEnvironmentTests {
    @Test("The local CLI refuses an unconfigured data root")
    func refusesMissingConfiguration() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 10)

        #expect(throws: LocalPlanCommandEnvironmentError.missingConfiguration) {
            try LocalPlanCommandEnvironment(
                dataStoreURL: root, selectedDate: date
            )
        }
    }

    @Test("The local CLI reuses the persisted Workday and selected-day authority")
    func reusesPersistedPlanAuthority() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        try persistEnabledMondayConfiguration(at: root)

        let environment = try LocalPlanCommandEnvironment(
            dataStoreURL: root, selectedDate: date,
            now: { self.mondayFixtureNow }, timeZone: fixtureTimeZone
        )
        let inspection = try environment.proposalService.inspect(date: date)
        #expect(inspection.plan == .empty(for: date))
        #expect(inspection.workday == SelectedDayPlanWorkday(
            isEnabled: true, startMinute: 9 * 60, endMinute: 20 * 60
        ))

        let block = SelectedDayPlanBlock(
            id: UUID(), kind: .focus, startMinute: 10 * 60 + 5,
            endMinute: 10 * 60 + 20, note: "CLI authority"
        )
        let proposal = try environment.proposalService.propose(
            PlanChangeRequest(date: date, operation: .create, block: block)
        )
        _ = try environment.proposalService.apply(
            proposalID: try #require(proposal.id),
            hash: try #require(proposal.hash),
            confirmationAcknowledged: true
        )

        let relaunched = try LocalPlanCommandEnvironment(
            dataStoreURL: root, selectedDate: date,
            now: { self.mondayFixtureNow }, timeZone: fixtureTimeZone
        )
        #expect(try relaunched.proposalService.inspect(date: date).plan.blocks
            == [block])
    }

    @Test("An open week sees four CLI commits and keeps a draft on its original revision")
    @MainActor
    func openWeekSeesIndependentCLIChanges() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try persistEnabledMondayConfiguration(at: root)
        let clock = ClockReading(wallTime: mondayFixtureNow,
                                 continuousTime: .init(scopeID: UUID(), seconds: 1_000))
        let app = try AppBootstrap.make(configuration: .live, liveClock: { clock },
            liveTimeZone: fixtureTimeZone, liveDataStoreURL: root, makeID: UUID.init)
        let reader = try #require(app.store.planCommandService)
        let week = (10...16).map { SelectedDayPlanDate(year: 2026, month: 8, day: $0) }
        let monday = week[0]
        let baseline = try Dictionary(uniqueKeysWithValues: week.map { ($0, try reader.load(for: $0)) })
        let initial = try #require(baseline[monday])
        #expect(initial.blocks.isEmpty)
        var displayed = SelectedDaySchedulePlans(weeklyPlans: baseline, selectedPlan: initial)
        let workday = try reader.workday(for: monday)
        var editor = SelectedDayPlanEditorState(plan: initial, workday: workday)
        let openedDraft = editor.createDraft(at: 13 * 60)
        #expect(openedDraft)
        editor.setDraftKind(.focus)
        let unsaved = try #require(editor.blockForSave())

        let writer = try LocalPlanCommandEnvironment(dataStoreURL: root, selectedDate: monday,
            now: { clock.wallTime }, timeZone: fixtureTimeZone)
        defer { try? writer.close() }
        let blocks = try (0..<4).map { index in
            let start = 10 * 60 + (index + 1) * 15
            let block = SelectedDayPlanBlock(id: UUID(), kind: index.isMultiple(of: 2) ? .focus : .rest,
                                             startMinute: start, endMinute: start + 15, note: "CLI \(index + 1)")
            let proposal = try writer.proposalService.propose(.init(date: monday, operation: .create, block: block))
            _ = try writer.proposalService.apply(proposalID: #require(proposal.id), hash: #require(proposal.hash),
                                                 confirmationAcknowledged: true)
            return block
        }

        let changes = try await reader.loadChanges(comparedTo: baseline)
        #expect(Set(changes.keys) == [monday])
        displayed.apply(changes, comparedTo: baseline, selectedDay: monday, inspectorOpen: true)
        let updated = try #require(displayed.weeklyPlans[monday])
        #expect(updated.revision == 4)
        #expect(updated.blocks == blocks)
        #expect(try await reader.loadChanges(comparedTo: displayed.weeklyPlans).isEmpty)
        #expect(editor.blockForSave() == unsaved)
        let editBase = try #require(displayed.selectedPlan)
        #expect(throws: PlanCommandServiceError.staleRevision(expected: 0, actual: 4)) {
            try reader.save(blocks: editBase.blocks + [unsaved], for: monday,
                            expectedRevision: editBase.revision, within: workday)
        }
        #expect(try reader.load(for: monday) == updated)

        var idle = SelectedDaySchedulePlans(weeklyPlans: baseline, selectedPlan: initial)
        idle.apply(changes, comparedTo: baseline, selectedDay: monday, inspectorOpen: false)
        #expect(idle.selectedPlan == updated)
        // An older async read completing after a local Save must not roll it back.
        let newest = try reader.save(blocks: blocks + [unsaved], for: monday, expectedRevision: 4, within: workday)
        idle.weeklyPlans[monday] = newest
        idle.selectedPlan = newest
        idle.apply(changes, comparedTo: baseline, selectedDay: monday, inspectorOpen: false)
        #expect(idle.weeklyPlans[monday] == newest)
        #expect(idle.selectedPlan == newest)
    }

    @Test("The local CLI rejects a different selected day before any write")
    func rejectsDifferentSelectedDay() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let selectedDate = SelectedDayPlanDate(year: 2026, month: 8, day: 10)
        let otherDate = SelectedDayPlanDate(year: 2026, month: 8, day: 11)
        try persistEnabledMondayConfiguration(at: root)
        let environment = try LocalPlanCommandEnvironment(
            dataStoreURL: root, selectedDate: selectedDate,
            now: { self.mondayFixtureNow }, timeZone: fixtureTimeZone
        )
        let request = PlanChangeRequest(
            date: otherDate,
            operation: .create,
            block: SelectedDayPlanBlock(
                id: UUID(), kind: .focus, startMinute: 10 * 60,
                endMinute: 10 * 60 + 15, note: "Wrong day"
            )
        )

        #expect(throws: PlanProposalServiceError.unsupportedDate(otherDate)) {
            try environment.proposalService.propose(request)
        }
        #expect(throws: PlanProposalServiceError.unsupportedDate(otherDate)) {
            try environment.proposalService.inspect(date: otherDate)
        }
    }

    @Test("Current local CLI day is always Gregorian even under a local timezone")
    func currentLocalDateUsesGregorianCalendar() {
        let timeZone = try! #require(TimeZone(identifier: "Pacific/Auckland"))
        let instant = Date(timeIntervalSince1970: 1_785_100_680)

        #expect(LocalPlanCommandEnvironment.currentLocalDate(
            now: instant, timeZone: timeZone
        ) == SelectedDayPlanDate(year: 2026, month: 7, day: 27))
    }

    @Test("The CLI rejects an elapsed current-day proposal without a write")
    func cliRejectsElapsedCurrentDayProposal() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = SelectedDayPlanDate(year: 2026, month: 8, day: 12)
        try persistEnabledWorkdayConfiguration(at: root, weekday: .wednesday)
        let environment = try LocalPlanCommandEnvironment(
            dataStoreURL: root,
            selectedDate: date,
            now: { Date(timeIntervalSince1970: 1_786_554_000) },
            timeZone: fixtureTimeZone
        )
        let elapsedBlock = SelectedDayPlanBlock(
            id: UUID(), kind: .focus, startMinute: 9 * 60,
            endMinute: 9 * 60 + 15, note: "Already elapsed"
        )

        #expect(throws: PlanProposalServiceError.pastTimeReadOnly) {
            try environment.proposalService.propose(PlanChangeRequest(
                date: date, operation: .create, block: elapsedBlock
            ))
        }
        #expect(
            try environment.proposalService.inspect(date: date).plan
                == .empty(for: date)
        )
    }

    private var fixtureTimeZone: TimeZone {
        try! #require(TimeZone(identifier: "America/Vancouver"))
    }

    private var mondayFixtureNow: Date {
        Date(timeIntervalSince1970: 1_786_381_200)
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-cli-environment-\(UUID())",
            directoryHint: .isDirectory
        )
    }

    private func persistEnabledMondayConfiguration(at root: URL) throws {
        try persistEnabledWorkdayConfiguration(at: root, weekday: .monday)
    }

    private func persistEnabledWorkdayConfiguration(
        at root: URL,
        weekday: Weekday
    ) throws {
        let initial = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var draft = GentleLoopConfigurationDraft(initial)
        let workday = try #require(draft.workdays.firstIndex {
            $0.weekday == weekday
        })
        draft.workdays[workday].enabled = true
        draft.workdays[workday].startMinute = 9 * 60
        draft.workdays[workday].endMinute = 20 * 60
        var saved = try draft.configuration()
        saved.workdayCalendar = .init(anchorTimeZoneIdentifier: fixtureTimeZone.identifier, baselineRules: saved.workdayRules)
        try FileGentleLoopConfigurationStore(
            url: root.appending(
                path: "configuration-v1.json",
                directoryHint: .notDirectory
            )
        ).save(saved)
    }
}
