import Darwin
import Foundation

import GentleLoopCore
import GentleLoopMacUI

@main
struct GentleLoopPlanCLI {
    static func main() {
        do {
            let invocation = try Invocation(arguments: Array(CommandLine.arguments.dropFirst()))
            let output = try run(invocation)
            try write(output, asJSON: invocation.json)
        } catch {
            let output = CLIOutput.failure(error)
            try? write(output, asJSON: CommandLine.arguments.contains("--json"))
            exit(1)
        }
    }

    private static func run(_ invocation: Invocation) throws -> CLIOutput {
        let target = try resolveTarget()
        // `where` names the calendar without opening it.
        if case .locate = invocation.command {
            return .location(CLILocation(edition: target.edition, dataFolder: target.dataFolder.path))
        }
        // Writes take the calendar's planning gate inside the environment.
        let environment = try target.open()
        let result = Result { try invocation.run(using: environment.proposalService) }
        try environment.close()
        return try result.get()
    }

    /// The calendar this command plans: the edition of the bundle that carries
    /// it (the founder's copy plans the founder's calendar), or, in Debug, an
    /// isolated acceptance or test store.
    private struct Target {
        let edition: String
        let dataFolder: URL
        let open: () throws -> LocalPlanCommandEnvironment
    }

    private static func resolveTarget() throws -> Target {
        #if DEBUG
        switch try bundledCLI() {
        case let .scheduledRest(root):
            return Target(edition: "scheduled-rest-acceptance", dataFolder: root) {
                try LocalPlanCommandEnvironment(dataStoreURL: root, now: Date.init, timeZone: .autoupdatingCurrent)
            }
        case .founder:
            // The founder's copy never takes a test-store override.
            return try liveTarget()
        case .standalone:
            if let target = try testStoreTarget() { return target }
        }
        #endif
        return try liveTarget()
    }

    private static func liveTarget() throws -> Target {
        // The app's Debug acceptance flags never redirect a command.
        let support = try FileManager.default.url(for: .applicationSupportDirectory,
                                                  in: .userDomainMask, appropriateFor: nil, create: false)
        let root = LiveDataStoreRoot.resolve(applicationSupportDirectory: support)
        let edition = GentleLoopDataEdition.current == .founder ? "founder" : "standard"
        return Target(edition: edition, dataFolder: root) {
            try LocalPlanCommandEnvironment(dataStoreURL: root)
        }
    }

    #if DEBUG
    private enum BundledCLI { case standalone, founder, scheduledRest(URL) }

    /// A Debug CLI inside a bundle plans only that bundle's calendar: the
    /// isolated scheduled-breaks acceptance calendar, or the founder edition's.
    /// Any other bundle is refused rather than falling back to standard data.
    private static func bundledCLI() throws -> BundledCLI {
        var count: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &count)
        guard count > 0 else { throw M3ExecutorAdmissionError.unsafeScope }
        var buffer = [CChar](repeating: 0, count: Int(count))
        guard _NSGetExecutablePath(&buffer, &count) == 0,
              let path = buffer.withUnsafeBufferPointer({ $0.baseAddress.flatMap { String(validatingCString: $0) } })
        else { throw M3ExecutorAdmissionError.unsafeScope }
        let launched = URL(fileURLWithPath: path).standardizedFileURL
        let executable = launched.resolvingSymlinksInPath()
        let enclosing = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        // A bundle anywhere above the CLI, on the path it was launched by or
        // the file it resolves to, counts; only the bundle's own Contents/MacOS
        // is a place its CLI can sit.
        func insideBundle(_ url: URL) -> Bool {
            url.deletingLastPathComponent().pathComponents.contains { $0.lowercased().hasSuffix(".app") }
        }
        guard insideBundle(launched) || insideBundle(executable) else { return .standalone }
        guard enclosing.pathExtension.lowercased() == "app",
              executable.deletingLastPathComponent().lastPathComponent == "MacOS",
              executable.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "Contents"
        else { throw M3ExecutorAdmissionError.unsafeScope }
        guard let bundle = Bundle(url: enclosing) else { throw M3ExecutorAdmissionError.unsafeScope }
        if let scope = try ScheduledRestAcceptanceScope.resolve(bundle: bundle) {
            guard let root = scope.isolatedDataRoot else { throw M3ExecutorAdmissionError.unsafeScope }
            return .scheduledRest(root)
        }
        // The edition comes from the main bundle; it must be this enclosing app.
        guard GentleLoopDataEdition.current == .founder,
              Bundle.main.bundleURL.resolvingSymlinksInPath().path == enclosing.path
        else { throw M3ExecutorAdmissionError.unsafeScope }
        return .founder
    }

    private static func testStoreTarget() throws -> Target? {
        let testEnvironment = ProcessInfo.processInfo.environment
        guard let path = testEnvironment["GENTLE_LOOP_CLI_TEST_STORE"], !path.isEmpty else { return nil }
        let now: () -> Date
        if let seconds = testEnvironment["GENTLE_LOOP_CLI_TEST_NOW"].flatMap(Double.init) {
            now = { Date(timeIntervalSince1970: seconds) }
        } else {
            now = Date.init
        }
        let timeZone = testEnvironment["GENTLE_LOOP_CLI_TEST_TIME_ZONE"].flatMap(TimeZone.init(identifier:)) ?? .autoupdatingCurrent
        let store = URL(fileURLWithPath: path, isDirectory: true)
        // A test store never names, or links into, either edition's live data.
        let support = try FileManager.default.url(for: .applicationSupportDirectory,
                                                  in: .userDomainMask, appropriateFor: nil, create: false)
        guard GentleLoopDataEdition.isIsolatedTestStore(store, applicationSupportDirectory: support) else {
            throw M3ExecutorAdmissionError.unsafeScope
        }
        return Target(edition: "test-store", dataFolder: store) {
            try LocalPlanCommandEnvironment(dataStoreURL: store, now: now, timeZone: timeZone)
        }
    }
    #endif
}

private struct Invocation {
    enum Command { case locate, inspect(SelectedDayPlanDate), propose(URL), apply(UUID, String, Bool) }
    let command: Command
    let json: Bool

    init(arguments: [String]) throws {
        json = arguments.contains("--json")
        // The app's launch flags (`--gl-…`) select test roots and scopes inside
        // the app; a command takes none, so no flag can move it off its calendar.
        guard !arguments.contains(where: { $0.hasPrefix("--gl-") }) else { throw CLIError.usage }
        guard let name = arguments.first else { throw CLIError.usage }
        func value(_ flag: String) throws -> String {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { throw CLIError.usage }
            return arguments[index + 1]
        }
        switch name {
        case "where": command = .locate
        case "inspect": command = .inspect(try Self.date(try value("--date")))
        case "propose": command = .propose(URL(fileURLWithPath: try value("--request")))
        case "apply":
            guard let id = UUID(uuidString: try value("--proposal-id")) else { throw CLIError.usage }
            command = .apply(id, try value("--hash"), (try value("--confirmation")) == "acknowledged")
        default: throw CLIError.usage
        }
    }

    func run(using service: PlanProposalService) throws -> CLIOutput {
        switch command {
        case .locate: preconditionFailure("where is answered without opening the calendar")
        case let .inspect(date): return .inspection(try service.inspect(date: date))
        case let .propose(url):
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                throw CLIError.requestUnreadable
            }
            let request: PlanChangeRequest
            do {
                request = try JSONDecoder().decode(
                    PlanChangeRequest.self, from: data
                )
            } catch {
                throw CLIError.invalidRequest
            }
            return .proposal(try service.propose(request))
        case let .apply(id, hash, acknowledged): return .application(try service.apply(proposalID: id, hash: hash, confirmationAcknowledged: acknowledged))
        }
    }

    private static func date(_ text: String) throws -> SelectedDayPlanDate {
        guard let date = SelectedDayPlanDate(iso8601Date: text) else {
            throw CLIError.invalidDate
        }
        return date
    }
}

private enum CLIOutput: Encodable {
    case location(CLILocation), inspection(PlanProposalInspection), proposal(PlanProposal), application(PlanProposalApplication), rejection(CLIRejection)
    enum CodingKeys: String, CodingKey { case status, payload, error }
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .location(value): try container.encode("located", forKey: .status); try container.encode(value, forKey: .payload)
        case let .inspection(value): try container.encode("inspected", forKey: .status); try container.encode(value, forKey: .payload)
        case let .proposal(value): try container.encode("proposed", forKey: .status); try container.encode(value, forKey: .payload)
        case let .application(value): try container.encode("applied", forKey: .status); try container.encode(value, forKey: .payload)
        case let .rejection(error):
            try container.encode("rejected", forKey: .status)
            try container.encode(error, forKey: .error)
        }
    }
    static func failure(_ error: Error) -> Self { .rejection(CLIRejection(error)) }

    var humanDescription: String {
        switch self {
        case let .location(value):
            return "Edition \(value.edition): plans the calendar in \(value.dataFolder). Nothing was opened."
        case let .inspection(value):
            let workdayState = value.workday.isEnabled ? "enabled" : "disabled"
            return "Plan \(value.plan.date.storageKey), revision \(value.plan.revision): \(value.plan.blocks.count) block(s). Workday \(workdayState). Supported: create, edit, move."
        case let .proposal(value):
            let summary = value.summary
            guard let id = value.id, let hash = value.hash else {
                return "No change will occur; no proposal can be applied. Constraints: \(summary.constraints.detail)."
            }
            let changes = summary.changes.map { change in
                "before [\(describe(change.before))], after [\(describe(change.after))]"
            }.joined(separator: "; ")
            return "Proposal \(id.uuidString) for \(summary.date.storageKey) at revision \(summary.baseRevision): \(summary.operation.rawValue), added \(summary.netAdded), changed \(summary.netChanged), moved \(summary.netMoved). Workday \(describe(summary.workday)); constraints \(summary.constraints.detail). \(changes). Present the JSON summary unchanged in conversation, obtain explicit confirmation, then apply with hash \(hash)."
        case let .application(value):
            let cleanup = value.proposalCleanupPending
                ? " Proposal cleanup is pending; do not retry this proposal."
                : ""
            return "Applied \(value.summary.operation.rawValue) to \(value.plan.date.storageKey). New revision \(value.plan.revision).\(cleanup)"
        case let .rejection(error):
            return "Rejected [\(error.code)]: \(error.message)"
        }
    }

    private func describe(_ block: SelectedDayPlanBlock?) -> String {
        guard let block else { return "none" }
        return "id \(block.id.uuidString), \(block.kind.rawValue), \(block.startMinute)-\(block.endMinute), note \(block.note.debugDescription), policy \(String(describing: block.startPolicyOverride)), grace \(String(describing: block.askFirstGraceOverride))"
    }

    private func describe(_ workday: SelectedDayPlanWorkday) -> String {
        "\(workday.isEnabled ? "enabled" : "disabled") \(workday.startMinute)-\(workday.endMinute)"
    }
}

private struct CLILocation: Encodable {
    let edition: String
    let dataFolder: String
}

private struct CLIRejection: Encodable {
    let code: String
    let message: String

    init(_ error: Error) {
        switch error {
        case CLIError.usage:
            code = "usage"
            message = "Use where, inspect --date YYYY-MM-DD, propose --request PATH, or apply --proposal-id UUID --hash SHA256 --confirmation acknowledged."
        case ScheduledRestPlanningError.busy:
            code = "calendar_busy"
            message = "Another calendar operation is in progress. Retry this command; no plan change was applied."
        case CLIError.requestUnreadable:
            code = "request_unreadable"
            message = "The proposal request file could not be read."
        case CLIError.invalidRequest:
            code = "invalid_request"
            message = "The proposal request is not a valid PlanChangeRequest JSON document."
        case CLIError.invalidDate:
            code = "invalid_date"
            message = "The date must be a real calendar date written as YYYY-MM-DD."
        case let error as PlanProposalServiceError:
            switch error {
            case .unsupportedOperation:
                code = "unsupported_operation"
                message = "Only create, edit, and move proposals are available in M2."
            case .blockNotFound:
                code = "block_not_found"
                message = "The target block no longer exists in this selected-day plan."
            case .blockAlreadyExists:
                code = "block_already_exists"
                message = "The requested block identifier already exists in this selected-day plan."
            case .invalidMove:
                code = "invalid_move"
                message = "A move may change only the block's start and end time."
            case .invalidPlan:
                code = "invalid_plan"
                message = "The proposed selected-day plan violates its Workday or block constraints."
            case .confirmationRequired:
                code = "confirmation_required"
                message = "No plan change was applied because explicit acknowledgement is required."
            case .proposalNotFound:
                code = "proposal_not_found"
                message = "The proposal is unavailable; inspect and propose again."
            case .invalidProposal:
                code = "invalid_proposal"
                message = "The saved proposal is invalid; inspect and propose again."
            case .proposalHashMismatch:
                code = "proposal_hash_mismatch"
                message = "The supplied proposal hash does not match the saved proposal."
            case .staleProposal:
                code = "stale_proposal"
                message = "The plan or Workday changed after proposal; inspect and propose again."
            case .revisionOverflow:
                code = "revision_overflow"
                message = "The selected-day plan revision cannot be advanced safely."
            case .unsupportedDate:
                code = "unsupported_date"
                message = "Choose a date from today through this Sunday, inclusive, in the plan's time zone. This range is checked again when applying a proposal."
            case .pastTimeReadOnly:
                code = "past_time_read_only"
                message = "Blocks that have already started are read-only, except the end of the Focus in progress: edit it to end later, up to the next block, or earlier, but not before now. Otherwise choose a block and time that have yet to start."
            }
        default:
            code = "local_plan_unavailable"
            message = "The local plan authority is unavailable; no plan change was applied."
        }
    }
}

private enum CLIError: Error { case usage, requestUnreadable, invalidRequest, invalidDate }

private func write(_ output: CLIOutput, asJSON: Bool) throws {
    let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(output)
    if asJSON { FileHandle.standardOutput.write(data); FileHandle.standardOutput.write(Data("\n".utf8)) }
    else { print(output.humanDescription) }
}
