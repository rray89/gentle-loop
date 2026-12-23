import Foundation
import Testing

@Suite("Launcher relaunch cleanup and exact-path selection")
struct LauncherLifecycleTests {

    private static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    @Test("Launcher regression suite passes with injected command seams")
    func launcherBehaviorRegressionSuitePasses() throws {
        let script = Self.repositoryRoot.appending(
            path: "script/tests/test_build_and_run_launch.sh"
        )
        #expect(FileManager.default.fileExists(atPath: script.path))

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path]
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        try process.run()
        process.waitUntilExit()

        let stdout = String(
            data: output.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""
        let stderr = String(
            data: error.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""
        if process.terminationStatus != 0 {
            Issue.record(
                "Launcher regression exited \(process.terminationStatus):\n\(stdout)\n\(stderr)"
            )
        }
        #expect(process.terminationStatus == 0)
    }

    @Test("Cleanup is ordered: terminate before build, wait before staging")
    func cleanupOrderingIsExact() throws {
        let launcher = try String(
            contentsOf: Self.repositoryRoot.appending(
                path: "script/build_and_run.sh"
            ),
            encoding: .utf8
        )

        let mainStart = try #require(
            launcher.range(of: "launcher_main() {")?.upperBound
        )
        let mainBody = String(launcher[mainStart...])

        let request = try #require(
            mainBody.range(of: "request_termination_of_existing_instances")?
                .lowerBound
        )
        let build = try #require(
            mainBody.range(of: "swift build \\")?.lowerBound
        )
        let wait = try #require(
            mainBody.range(of: "wait_for_existing_instances_to_exit")?
                .lowerBound
        )
        let stage = try #require(
            mainBody.range(of: "rm -rf \"$APP_BUNDLE\"")?.lowerBound
        )
        #expect(request < build)
        #expect(build < wait)
        #expect(wait < stage)

        #expect(
            !launcher.contains("pkill"),
            "Fire-and-forget pkill must not replace the ordered wait."
        )
        #expect(launcher.contains(
            "Refusing to stage or launch while prior instances remain."
        ))
    }

    @Test("Launch verification matches the exact staged bundle executable")
    func launchVerificationMatchesExactBundlePath() throws {
        let launcher = try String(
            contentsOf: Self.repositoryRoot.appending(
                path: "script/build_and_run.sh"
            ),
            encoding: .utf8
        )

        #expect(launcher.contains(
            "\"$PS_COMMAND\" -axww -o pid=,command="
        ))
        #expect(launcher.contains(
            "[[ \"$command\" == \"$APP_BINARY\""
        ))
        #expect(launcher.contains(
            "No process for the staged bundle executable appeared:"
        ))
    }

    @Test("Ordinary live mode stays free of fixtures and forced reminders")
    func liveModeHasNoFixtureArguments() throws {
        let launcher = try String(
            contentsOf: Self.repositoryRoot.appending(
                path: "script/build_and_run.sh"
            ),
            encoding: .utf8
        )

        let openLiveStart = try #require(
            launcher.range(of: "open_live() {")?.upperBound
        )
        let openLiveEnd = try #require(
            launcher.range(
                of: "}",
                range: openLiveStart..<launcher.endIndex
            )?.lowerBound
        )
        let openLive = String(launcher[openLiveStart..<openLiveEnd])

        #expect(openLive.contains("/usr/bin/open -n \"$APP_BUNDLE\""))
        #expect(!openLive.contains("--args"))
        #expect(!openLive.contains("--gl-"))
    }

    @Test("Reminder-preview cleanup is armed before launch and stays bounded")
    func reminderPreviewCleanupStaysBounded() throws {
        let launcher = try String(
            contentsOf: Self.repositoryRoot.appending(
                path: "script/build_and_run.sh"
            ),
            encoding: .utf8
        )

        #expect(launcher.contains(
            "REMINDER_PREVIEW_SECONDS=\"${GENTLE_LOOP_REMINDER_PREVIEW_SECONDS:-120}\""
        ))

        let reminderCaseStart = try #require(
            launcher.range(of: "reminder-preview|--reminder-preview)")?
                .upperBound
        )
        let reminderCaseEnd = try #require(
            launcher.range(
                of: ";;",
                range: reminderCaseStart..<launcher.endIndex
            )?.lowerBound
        )
        let reminderCase = String(
            launcher[reminderCaseStart..<reminderCaseEnd]
        )
        let begin = try #require(
            reminderCase.range(of: "begin_reminder_fixture_lifetime")?
                .lowerBound
        )
        let open = try #require(
            reminderCase.range(of: "open_reminder_preview")?.lowerBound
        )
        let verify = try #require(
            reminderCase.range(of: "verify_launch")?.lowerBound
        )
        let schedule = try #require(
            reminderCase.range(of: "schedule_reminder_fixture_cleanup")?
                .lowerBound
        )
        let health = try #require(
            reminderCase.range(of: "verify_runtime_health")?.lowerBound
        )
        #expect(begin < open)
        #expect(open < verify)
        #expect(verify < schedule)
        #expect(schedule < health)

        #expect(launcher.contains("REMINDER_PREVIEW_STARTED_AT=\"$(date +%s)\""))
        #expect(launcher.contains("REMINDER_PREVIEW_SECONDS > 300"))
        #expect(launcher.contains(
            "remaining=$(( REMINDER_PREVIEW_SECONDS - elapsed ))"
        ))
        #expect(launcher.contains(
            "REMINDER_CLEANUP_PID_FILE=\"$(mktemp "
        ))
        #expect(launcher.contains("sleep \"$REMINDER_PREVIEW_SECONDS\""))
        #expect(launcher.contains("reminder_fixture_process_pids"))
    }
}
