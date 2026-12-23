import Foundation
import XCTest

import GentleLoopCore
@testable import GentleLoopMacUI

final class GentleLoopPlanCLIProcessTests: XCTestCase {
    func testInvalidAndOutOfRangeDatesHaveStableJSONRejections() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try persistEnabledConfiguration(at: root)

        let invalid = try run(
            store: root, "inspect", "--date", "2026-02-31", "--json"
        )
        XCTAssertEqual(invalid.status, 1)
        XCTAssertEqual(invalid.errorCode, "invalid_date")

        // Local Wednesday on the week that crosses New Year's Day.
        let wednesday = try clock(at: "2026-12-30T18:00:00Z")
        for date in ["2026-12-30", "2027-01-01", "2027-01-03"] {
            let result = try run(store: root, environment: wednesday, "inspect", "--date", date, "--json")
            XCTAssertEqual(result.status, 0, date)
            XCTAssertEqual(try result.decodePayload(PlanProposalInspection.self).plan.date.storageKey, date)
        }
        for date in ["2026-12-27", "2026-12-29", "2027-01-04"] {
            let result = try run(store: root, environment: wednesday, "inspect", "--date", date, "--json")
            XCTAssertEqual(result.status, 1, date)
            XCTAssertEqual(result.errorCode, "unsupported_date", date)
        }
        let nextMonday = try propose("2027-01-04", store: root, environment: wednesday)
        XCTAssertEqual(nextMonday.status, 1)
        XCTAssertEqual(nextMonday.errorCode, "unsupported_date")

        // It's already Monday in UTC, but still Sunday in the plan's zone.
        let sunday = try clock(at: "2027-01-04T07:59:00Z")
        for (date, status) in [("2027-01-02", 1), ("2027-01-03", 0), ("2027-01-04", 1)] {
            let result = try run(store: root, environment: sunday, "inspect", "--date", date, "--json")
            XCTAssertEqual(result.status, Int32(status), date)
            XCTAssertEqual(result.errorCode, status == 0 ? nil : "unsupported_date", date)
        }
    }

    func testFutureSundayProposalRequiresConfirmationAndItsOwnDayRevision() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try persistEnabledConfiguration(at: root)
        let friday = try clock(at: "2026-12-04T22:00:00Z")
        let sunday = "2026-12-06"
        let sundayDate = try XCTUnwrap(SelectedDayPlanDate(iso8601Date: sunday))
        func inspectSunday() throws -> SelectedDayPlan {
            let result = try run(store: root, environment: friday, "inspect", "--date", sunday, "--json")
            return try result.decodePayload(PlanProposalInspection.self).plan
        }

        XCTAssertEqual(try inspectSunday(), .empty(for: sundayDate))
        let candidate = try propose(sunday, store: root, environment: friday).decodePayload(PlanProposal.self)
        let competing = try propose(sunday, store: root, environment: friday).decodePayload(PlanProposal.self)
        XCTAssertEqual(candidate.summary.baseRevision, 0)
        XCTAssertEqual(candidate.summary.date, sundayDate)
        let denied = try apply(candidate, store: root, environment: friday, confirmation: "no")
        XCTAssertEqual(denied.status, 1)
        XCTAssertEqual(denied.errorCode, "confirmation_required")
        XCTAssertEqual(try inspectSunday(), .empty(for: sundayDate))

        let applied = try apply(candidate, store: root, environment: friday).decodePayload(PlanProposalApplication.self)
        XCTAssertEqual(applied.plan.revision, 1)
        XCTAssertEqual(applied.plan.blocks, candidate.summary.changes.compactMap(\.after))
        let stale = try apply(competing, store: root, environment: friday)
        XCTAssertEqual(stale.status, 1)
        XCTAssertEqual(stale.errorCode, "stale_proposal")
        XCTAssertEqual(try inspectSunday(), applied.plan)
        let today = try run(store: root, environment: friday, "inspect", "--date", "2026-12-04", "--json")
        XCTAssertEqual(try today.decodePayload(PlanProposalInspection.self).plan.revision, 0)

        let original = try XCTUnwrap(applied.plan.blocks.first)
        let edited = SelectedDayPlanBlock(id: original.id, kind: original.kind,
                                          startMinute: 600, endMinute: 615, note: "Updated note")
        let edit = PlanChangeRequest(date: sundayDate, operation: .edit, block: edited)
        let editProposal = try propose(edit, store: root, environment: friday).decodePayload(PlanProposal.self)
        let editResult = try apply(editProposal, store: root, environment: friday).decodePayload(PlanProposalApplication.self)
        XCTAssertEqual(editResult.plan.blocks, [edited])

        let moved = SelectedDayPlanBlock(id: edited.id, kind: edited.kind,
                                          startMinute: 630, endMinute: 645, note: edited.note)
        let move = PlanChangeRequest(date: sundayDate, operation: .move, block: moved)
        let moveProposal = try propose(move, store: root, environment: friday).decodePayload(PlanProposal.self)
        let moveResult = try apply(moveProposal, store: root, environment: friday).decodePayload(PlanProposalApplication.self)
        XCTAssertEqual(moveResult.plan.revision, 3)
        XCTAssertEqual(moveResult.plan.blocks, [moved])

        let sundayAtStart = try clock(at: "2026-12-06T18:30:00Z")
        let later = SelectedDayPlanBlock(id: moved.id, kind: moved.kind,
                                         startMinute: 660, endMinute: 675, note: moved.note)
        let startedMove = PlanChangeRequest(date: sundayDate, operation: .move, block: later)
        let blocked = try propose(startedMove, store: root, environment: sundayAtStart)
        XCTAssertEqual(blocked.status, 1)
        XCTAssertEqual(blocked.errorCode, "past_time_read_only")
        let sundayReadback = try run(store: root, environment: sundayAtStart, "inspect", "--date", sunday, "--json")
        let startedPlan = try sundayReadback.decodePayload(PlanProposalInspection.self).plan
        XCTAssertEqual(startedPlan.revision, moveResult.plan.revision)
        XCTAssertEqual(startedPlan.blocks, [moved])
        XCTAssertEqual(startedPlan.immutableBlockIDs, [moved.id])
    }

    func testApplyRechecksDateAndStartAfterDayAndWeekRollover() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try persistEnabledConfiguration(at: root)
        let friday = try clock(at: "2026-12-04T22:00:00Z")
        let saturday = try propose("2026-12-05", store: root, environment: friday).decodePayload(PlanProposal.self)
        let sunday = try propose("2026-12-06", store: root, environment: friday).decodePayload(PlanProposal.self)
        let sundayAtBlockStart = try clock(at: "2026-12-06T18:00:00Z")
        let yesterday = try apply(saturday, store: root, environment: sundayAtBlockStart)
        XCTAssertEqual(yesterday.status, 1)
        XCTAssertEqual(yesterday.errorCode, "unsupported_date")
        let started = try apply(sunday, store: root, environment: sundayAtBlockStart)
        XCTAssertEqual(started.status, 1)
        XCTAssertEqual(started.errorCode, "past_time_read_only")
        let rolledWeek = try apply(sunday, store: root, environment: clock(at: "2026-12-07T08:00:00Z"))
        XCTAssertEqual(rolledWeek.status, 1)
        XCTAssertEqual(rolledWeek.errorCode, "unsupported_date")

        let monday = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-07T08:00:00Z"))
        for proposal in [saturday, sunday] {
            let date = proposal.summary.date
            let readback = try LocalPlanCommandEnvironment(
                dataStoreURL: root, selectedDate: date,
                now: { monday },
                timeZone: try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
            )
            defer { try? readback.close() }
            XCTAssertEqual(try readback.proposalService.inspect(date: date).plan, .empty(for: date))
        }
    }

    func testCurrentDayElapsedProposalHasStableNoWriteRejection() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try persistEnabledConfiguration(at: root)
        let requestURL = root.appending(
            path: "elapsed-request.json", directoryHint: .notDirectory
        )
        let request = PlanChangeRequest(
            date: SelectedDayPlanDate(year: 2026, month: 7, day: 20),
            operation: .create,
            block: SelectedDayPlanBlock(
                id: UUID(), kind: .focus,
                startMinute: 9 * 60, endMinute: 9 * 60 + 15,
                note: "Elapsed CLI request"
            )
        )
        try JSONEncoder().encode(request).write(to: requestURL)

        let result = try run(
            store: root,
            environment: [
                "GENTLE_LOOP_CLI_TEST_NOW": "1784566800",
                "GENTLE_LOOP_CLI_TEST_TIME_ZONE": "America/Vancouver",
            ],
            "propose", "--request", requestURL.path, "--json"
        )

        XCTAssertEqual(result.status, 1)
        XCTAssertEqual(result.errorCode, "past_time_read_only")
        let environment = try LocalPlanCommandEnvironment(
            dataStoreURL: root,
            selectedDate: request.date,
            now: { Date(timeIntervalSince1970: 1_784_566_800) },
            timeZone: try XCTUnwrap(TimeZone(identifier: "America/Vancouver"))
        )
        defer { try? environment.close() }
        XCTAssertEqual(
            try environment.proposalService.inspect(date: request.date).plan,
            .empty(for: request.date)
        )
    }

    #if DEBUG
    func testBundledCLIOnPATHStaysInItsCalendarAndFreezesProposalsDuringExecution() throws {
        let scope = try M3ExecutorLaunchScope.makeOwnedTestScope()
        defer { try? FileManager.default.removeItem(at: scope.directory) }
        let root = try XCTUnwrap(scope.isolatedDataRoot)
        try persistEnabledConfiguration(at: root)
        let fm = FileManager.default
        let contents = scope.directory.appending(path: "Fixture.app/Contents")
        let binaries = contents.appending(path: "MacOS")
        let resources = contents.appending(path: "Resources")
        try fm.createDirectory(at: binaries, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        let cli = URL(fileURLWithPath: fm.currentDirectoryPath).appending(path: ".build/debug/GentleLoopPlanCLI")
        try fm.copyItem(at: cli, to: binaries.appending(path: "GentleLoopPlanCLI"))
        let plist: [String: Any] = ["CFBundleIdentifier": "com.gentleloop.test.cli",
            "CFBundleExecutable": "GentleLoopPlanCLI", "CFBundlePackageType": "APPL",
            "GentleLoopIsolatedScheduledRestOnly": true]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        try Data(scope.directory.path.utf8).write(to: resources.appending(path: "ScheduledRestScope.txt"))
        let date = WorkdayCalendar.date(at: Date(), in: .current).storageKey
        func invoke(_ args: [String]) throws -> CLIResult {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.currentDirectoryURL = scope.directory
            process.arguments = ["GentleLoopPlanCLI"] + args
            // A fallback to the ordinary path would read this invalid test store.
            process.environment = ["PATH": binaries.path, "GENTLE_LOOP_CLI_TEST_STORE": "/dev/null/calendar"]
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return try decodeCLIResult(data, status: process.terminationStatus)
        }
        XCTAssertEqual(try invoke(["inspect", "--date", date, "--json"]).status, 0)
        try scope.withPlanningGate {
            XCTAssertThrowsError(try scope.withPlanningGate {})
        }
        // A selection left by the two-process build no longer makes the calendar read-only.
        try Data("askFirst".utf8).write(to: scope.scheduledRestSelectionURL)
        let request = PlanChangeRequest(date: try XCTUnwrap(SelectedDayPlanDate(iso8601Date: date)), operation: .create,
            block: .init(id: UUID(), kind: .focus, startMinute: 1380, endMinute: 1410, note: "Late"))
        try JSONEncoder().encode(request).write(to: scope.directory.appending(path: "request.json"))
        let rejected = try invoke(["propose", "--request", "request.json", "--json"])
        XCTAssertNotEqual(rejected.errorCode, "planning_finished")
        XCTAssertEqual(try invoke(["inspect", "--date", date, "--json"]).status, 0)
    }

    /// The founder bundle's own CLI names the founder calendar, even when a
    /// test-store override is present; `where` never opens that calendar.
    func testFounderBundledCLIPlansOnlyTheFounderCalendar() throws {
        // As staged: the app is the bundle's executable and the CLI sits beside it.
        let fixture = try makeBundledCLIFixture(info: [
            "CFBundleIdentifier": "com.gentleloop.mac.founder",
            "CFBundleExecutable": "Gentle Loop Founder", "CFBundlePackageType": "APPL",
            "GLDataEdition": "founder",
        ])
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = fixture.directory.appending(path: "test-store")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: false)
        // A test store does not redirect it.
        let located = try runBundled(fixture.cli, ["where", "--json"], environment: ["GENTLE_LOOP_CLI_TEST_STORE": store.path])
        let payload = try XCTUnwrap(located.payload as? [String: String])
        XCTAssertEqual(located.status, 0)
        XCTAssertEqual(payload["edition"], "founder")
        XCTAssertEqual(payload["dataFolder"], support.appending(path: "Gentle Loop Founder").path)
        // The app's launch flags are refused before any command opens a calendar.
        let date = WorkdayCalendar.date(at: Date(), in: .current).storageKey
        for arguments in [["where", "--json", "--gl-history-production-check-root", store.path],
                          ["inspect", "--date", date, "--json", "--gl-history-production-check-root", store.path],
                          ["propose", "--request", "request.json", "--json", "--gl-launch-check-scope", store.path]] {
            let refused = try runBundled(fixture.cli, arguments, environment: [:])
            XCTAssertNotEqual(refused.status, 0)
            XCTAssertEqual(refused.errorCode, "usage")
        }
    }

    func testCLILinkedFromInsideABundleIsRefused() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appending(path: "gentle-loop-cli-link-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: directory) }
        let outside = directory.appending(path: "bin/GentleLoopPlanCLI")
        try fm.createDirectory(at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: URL(fileURLWithPath: fm.currentDirectoryPath).appending(path: ".build/debug/GentleLoopPlanCLI"),
                        to: outside)
        for bundleName in ["Unknown.app", "Upper.APP"] {
            let binaries = directory.appending(path: "\(bundleName)/Contents/MacOS")
            try fm.createDirectory(at: binaries, withIntermediateDirectories: true)
            let link = binaries.appending(path: "GentleLoopPlanCLI")
            try fm.createSymbolicLink(at: link, withDestinationURL: outside)
            let refused = try runBundled(link, ["where", "--json"], environment: [:])
            XCTAssertNotEqual(refused.status, 0, bundleName)
            XCTAssertNil(refused.payload, bundleName)
        }
    }

    func testCLIElsewhereInsideABundleIsRefused() throws {
        let fixture = try makeBundledCLIFixture(info: [
            "CFBundleIdentifier": "com.gentleloop.test.unknown",
            "CFBundleExecutable": "Unknown", "CFBundlePackageType": "APPL",
        ], cliDirectory: "Resources/bin")
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let refused = try runBundled(fixture.cli, ["where", "--json"], environment: [:])
        XCTAssertNotEqual(refused.status, 0)
        XCTAssertNil(refused.payload)
    }

    func testUnknownBundledCLIIsRefusedRatherThanUsingStandardData() throws {
        let fixture = try makeBundledCLIFixture(info: [
            "CFBundleIdentifier": "com.gentleloop.test.unknown",
            "CFBundleExecutable": "GentleLoopPlanCLI", "CFBundlePackageType": "APPL",
        ])
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let refused = try runBundled(fixture.cli, ["where", "--json"], environment: [:])
        XCTAssertNotEqual(refused.status, 0)
        XCTAssertNil(refused.payload)
    }

    func testStandaloneCLINamesItsTestStore() throws {
        let store = FileManager.default.temporaryDirectory.appending(path: "gentle-loop-cli-where-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: store) }
        let located = try run(store: store, "where", "--json")
        let payload = try XCTUnwrap(located.payload as? [String: String])
        XCTAssertEqual(payload["edition"], "test-store")
        XCTAssertEqual(payload["dataFolder"], store.path)
    }

    private func makeBundledCLIFixture(info: [String: Any], cliDirectory: String = "MacOS") throws -> (directory: URL, cli: URL) {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appending(path: "gentle-loop-cli-bundle-\(UUID().uuidString)")
        let contents = directory.appending(path: "Fixture.app/Contents")
        let binaries = contents.appending(path: cliDirectory)
        try fm.createDirectory(at: binaries, withIntermediateDirectories: true)
        let built = URL(fileURLWithPath: fm.currentDirectoryPath).appending(path: ".build/debug/GentleLoopPlanCLI")
        let cli = binaries.appending(path: "GentleLoopPlanCLI")
        try fm.copyItem(at: built, to: cli)
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        return (directory, cli)
    }

    private func runBundled(_ cli: URL, _ arguments: [String], environment: [String: String]) throws -> CLIResult {
        let process = Process()
        process.executableURL = cli
        process.arguments = arguments
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return try decodeCLIResult(data, status: process.terminationStatus)
    }
    #endif

    private func run(
        store: URL,
        environment: [String: String] = [:],
        _ arguments: String...
    ) throws -> CLIResult {
        let process = Process()
        process.executableURL = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath
        ).appending(path: ".build/debug/GentleLoopPlanCLI")
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(
            environment.merging(
                ["GENTLE_LOOP_CLI_TEST_STORE": store.path],
                uniquingKeysWith: { _, storePath in storePath }
            ),
            uniquingKeysWith: { _, injected in injected }
        )
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return try decodeCLIResult(data, status: process.terminationStatus)
    }

    private func decodeCLIResult(_ data: Data, status: Int32) throws -> CLIResult {
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let error = object?["error"] as? [String: Any]
        return CLIResult(status: status, errorCode: error?["code"] as? String,
                         payload: object?["payload"])
    }

    private struct CLIResult {
        let status: Int32
        let errorCode: String?
        let payload: Any?

        func decodePayload<T: Decodable>(_ type: T.Type) throws -> T {
            XCTAssertEqual(status, 0, errorCode ?? "Missing payload")
            let data = try JSONSerialization.data(withJSONObject: XCTUnwrap(payload))
            return try JSONDecoder().decode(type, from: data)
        }
    }

    private func clock(at timestamp: String) throws -> [String: String] {
        let instant = try XCTUnwrap(ISO8601DateFormatter().date(from: timestamp))
        return ["GENTLE_LOOP_CLI_TEST_NOW": String(instant.timeIntervalSince1970),
                "GENTLE_LOOP_CLI_TEST_TIME_ZONE": "America/Los_Angeles"]
    }

    private func propose(_ date: String, store: URL, environment: [String: String]) throws -> CLIResult {
        let request = PlanChangeRequest(
            date: try XCTUnwrap(SelectedDayPlanDate(iso8601Date: date)), operation: .create,
            block: .init(id: UUID(), kind: .focus, startMinute: 600, endMinute: 615, note: "CLI week check")
        )
        return try propose(request, store: store, environment: environment)
    }

    private func propose(_ request: PlanChangeRequest, store: URL, environment: [String: String]) throws -> CLIResult {
        let requestURL = store.appending(path: "request.json")
        try JSONEncoder().encode(request).write(to: requestURL)
        return try run(store: store, environment: environment, "propose", "--request", requestURL.path, "--json")
    }

    private func apply(_ proposal: PlanProposal, store: URL, environment: [String: String],
                       confirmation: String = "acknowledged") throws -> CLIResult {
        try run(store: store, environment: environment, "apply",
                "--proposal-id", XCTUnwrap(proposal.id).uuidString, "--hash", XCTUnwrap(proposal.hash),
                "--confirmation", confirmation, "--json")
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-cli-process-\(UUID())",
            directoryHint: .isDirectory
        )
    }

    private func persistEnabledConfiguration(at root: URL) throws {
        let initial = GentleLoopConfiguration.fresh(makeID: UUID.init)
        var draft = GentleLoopConfigurationDraft(initial)
        for index in draft.workdays.indices {
            draft.workdays[index].enabled = true
            draft.workdays[index].startMinute = 9 * 60
            draft.workdays[index].endMinute = 20 * 60
        }
        try FileGentleLoopConfigurationStore(
            url: root.appending(
                path: "configuration-v1.json",
                directoryHint: .notDirectory
            )
        ).save(try draft.configuration())
    }
}
