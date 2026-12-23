import Foundation
import Testing

import GentleLoopCore
@testable import GentleLoopMacUI

@Suite("UI-test launch configuration")
struct UITestConfigurationTests {
    @Test("Desktop launch keeps the Dock and fixture status entry reachable")
    @MainActor
    func desktopReachabilityUsesRegularAppAndSharedStatusContent() throws {
        #expect(SystemAppLifecycleMonitor.launchActivationPolicy == .regular)

        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let infoPlist = try String(
            contentsOf: repositoryRoot.appending(
                path: "Apps/GentleLoopMac/Support/Info.plist"
            ),
            encoding: .utf8
        )
        #expect(
            !infoPlist.contains("<key>LSUIElement</key>"),
            "The packaged app must remain a regular Dock and Command-Tab app."
        )

        let appSource = try String(
            contentsOf: repositoryRoot.appending(
                path: "Apps/GentleLoopMac/App/GentleLoopApp.swift"
            ),
            encoding: .utf8
        )
        #expect(!appSource.contains("MenuBarExtra"))
        #expect(appSource.contains("PersistentStatusItemController("))
        #expect(appSource.contains("MenuBarStatusLabel("))
        #expect(appSource.contains("StatusMenuContent("))
        #expect(appSource.contains(
            ".fixtureAccessibility(\n"
            + "                            bootstrap.host == nil"
        ))
        #expect(!appSource.contains(
            "if fixtureHost == nil {\n                StatusMenuContent(store: store)"
        ))
    }

    @Test("Onboarding has its own window and Schedule follows presentation policy")
    func normalOnboardingWindowAndFixtureRemain() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appSource = try String(
            contentsOf: repositoryRoot.appending(
                path: "Apps/GentleLoopMac/App/GentleLoopApp.swift"
            ),
            encoding: .utf8
        )

        #expect(!appSource.contains("id: \"schedule-preview\""))
        #expect(AppPresentationPolicy.Window.onboarding.rawValue == "onboarding")
        #expect(appSource.contains(
            "id: \"onboarding\"\n"
            + "        ) {\n"
            + "            OnboardingSceneContent(store: store)"
        ))
        // Finish Setup in the normal window opens or raises the main window;
        // the Debug fixture host below keeps plain dismissal.
        #expect(appSource.contains(
            "OnboardingView(store: store, onFinish: openPrimaryWindow)"
        ))
        let openOrRaisePrimaryWindow = """
                private func openPrimaryWindow() {
                    guard
                        !GentleLoopPrimaryWindowActivation
                            .activateExistingPrimaryWindow()
                    else {
                        return
                    }
                    openWindow(id: AppPresentationPolicy.Window.main.rawValue)
            """
        #expect(appSource.contains(openOrRaisePrimaryWindow))
        // The production Finish Setup button runs the tested finishSetup
        // path with the scene's hook, not a separate save-then-dismiss.
        let onboardingSource = try String(
            contentsOf: repositoryRoot.appending(
                path: "Apps/GentleLoopMac/Sources/GentleLoopMacUI/Views/OnboardingView.swift"
            ),
            encoding: .utf8
        )
        let normalizedOnboarding = onboardingSource
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        #expect(normalizedOnboarding.contains(
            #"Button(L10n.string("onboarding.finish")) { finish() }"#
        ))
        // A reopened setup shows the store's draft, not the submitted one,
        // and the save carries the Reset generation the draft was read in.
        // The isolated setup host keeps its window (dismissOnCompletion).
        let finishHandling: String = """
            switch await OnboardingView.finishSetup( progress, \
            readIn: draftGeneration, store: store, \
            onFinish: onFinish, \
            dismiss: { if dismissOnCompletion { dismiss() } } ) { \
            case .finished, .closed, .supersededByReset: break \
            case let .reopened(current): progress = current \
            case let .failed(key): feedbackKey = key }
            """
        #expect(normalizedOnboarding.contains(finishHandling))
        // Every setup step save carries it too, so a page task started
        // before a Reset cannot save its old draft over the fresh one.
        let stepSaves = normalizedOnboarding
            .components(separatedBy: "store.saveOnboardingProgress(")
            .dropFirst()
        #expect(stepSaves.count == 2)
        #expect(stepSaves.allSatisfy {
            $0.prefix(40).contains(", readIn: draftGeneration )")
        })
        // So does every store action the page sends.
        let pageSends = normalizedOnboarding
            .components(separatedBy: "store.send(")
            .dropFirst()
        #expect(pageSends.count == 1)
        #expect(pageSends.allSatisfy {
            $0.hasPrefix(" .startBreakPreview, readIn: draftGeneration )")
        })
        #expect(
            onboardingSource.components(separatedBy: "completeOnboarding(")
                .count == 2
        )
        #expect(appSource.contains(
            "fixtureHost == nil && !store.onboardingProgress.isCompleted\n"
            + "                ? .presented\n"
            + "                : .suppressed"
        ))
        #expect(appSource.contains(
            "AppPresentationPolicy.mainWindowLaunchBehavior("
        ))
        #expect(appSource.contains(
            "else if fixtureHost == .onboarding {\n"
            + "                    OnboardingView(store: store)"
        ))
        #expect(!appSource.contains("openWindow(id: \"onboarding\")"))
        #expect(appSource.contains(
            ".windowResizability(.contentSize)\n        .restorationBehavior(.disabled)\n        .defaultLaunchBehavior("
        ))
    }

    @Test("A complete allowlisted fixture decodes deterministically")
    func completeFixtureDecodes() throws {
        let storeURL = URL(fileURLWithPath: "/private/tmp/gentle-loop-ui-test")
        let configuration = try AppLaunchConfiguration.resolve(
            arguments: [
                "Gentle Loop",
                "--gl-ui-testing",
                "--gl-host", "popover",
                "--gl-fixture", "focus-afternoon",
                "--gl-time", "2026-07-26T21:18:00Z",
                "--gl-time-zone", "America/Vancouver",
                "--gl-appearance", "dark",
                "--gl-temporary-store", storeURL.path,
            ],
            allowsFixtures: true
        )

        #expect(configuration == .uiTest(UIFixtureConfiguration(
            host: .popover,
            fixture: .focusAfternoon,
            wallTime: Date(timeIntervalSince1970: 1_785_100_680),
            timeZoneIdentifier: "America/Vancouver",
            appearance: .dark,
            temporaryStoreURL: storeURL.standardizedFileURL
        )))
    }

    @Test("Customer builds ignore every fixture argument")
    func releaseGateIgnoresHostileArguments() throws {
        let configuration = try AppLaunchConfiguration.resolve(
            arguments: [
                "Gentle Loop",
                "--gl-ui-testing",
                "--gl-host", "popover",
                "--gl-fixture", "focus-afternoon",
                "--gl-time", "2026-07-26T21:18:00Z",
                "--gl-time-zone", "America/Vancouver",
                "--gl-appearance", "dark",
                "--gl-temporary-store", "/private/tmp/hostile",
            ],
            allowsFixtures: false
        )

        #expect(configuration == .live)
    }

    @Test("Arguments without the UI-test sentinel are ignored")
    func sentinelIsRequired() throws {
        let configuration = try AppLaunchConfiguration.resolve(
            arguments: [
                "Gentle Loop",
                "--gl-host", "popover",
                "--gl-fixture", "focus-afternoon",
                "--gl-temporary-store", "/private/tmp/ignored",
            ],
            allowsFixtures: true
        )

        #expect(configuration == .live)
    }

    @Test("Accessibility fixture axes decode independently of color appearance")
    func accessibilityAxesDecode() throws {
        let configuration = try AppLaunchConfiguration.resolve(
            arguments: [
                "Gentle Loop",
                "--gl-ui-testing",
                "--gl-host", "today",
                "--gl-fixture", "focus-afternoon",
                "--gl-time", "2026-07-26T21:18:00Z",
                "--gl-time-zone", "America/Vancouver",
                "--gl-appearance", "dark",
                "--gl-lifecycle", "sleeping",
                "--gl-reduce-motion", "true",
                "--gl-reduce-transparency", "true",
                "--gl-increase-contrast", "true",
                "--gl-continuous-scope",
                "00000000-0000-0000-0000-0000000000a1",
                "--gl-continuous-time", "4242.5",
                "--gl-temporary-store",
                "/private/tmp/gentle-loop-accessibility",
            ],
            allowsFixtures: true
        )

        guard case let .uiTest(fixture) = configuration else {
            Issue.record("Expected an active UI-test fixture")
            return
        }
        #expect(fixture.accessibility == FixtureAccessibilityOptions(
            reduceMotion: true,
            reduceTransparency: true,
            increaseContrast: true
        ))
        #expect(fixture.lifecycle == .sleeping)
        #expect(fixture.continuousTime == ContinuousClockReading(
            scopeID: UUID(
                uuidString: "00000000-0000-0000-0000-0000000000a1"
            )!,
            seconds: 4_242.5
        ))
    }

    @Test("Insights can host the production main window deterministically")
    func insightsHostDecodes() throws {
        let configuration = try AppLaunchConfiguration.resolve(
            arguments: [
                "Gentle Loop",
                "--gl-ui-testing",
                "--gl-host", "insights",
                "--gl-fixture", "focus-afternoon",
                "--gl-time", "2026-07-26T21:18:00Z",
                "--gl-time-zone", "America/Vancouver",
                "--gl-appearance", "light",
                "--gl-temporary-store",
                "/private/tmp/gentle-loop-insights",
            ],
            allowsFixtures: true
        )

        guard case let .uiTest(fixture) = configuration else {
            Issue.record("Expected an active UI-test fixture")
            return
        }
        #expect(fixture.host == .insights)
    }

    @Test("Schedule can host the production M1 preview deterministically")
    func scheduleHostDecodes() throws {
        let configuration = try AppLaunchConfiguration.resolve(
            arguments: [
                "Gentle Loop",
                "--gl-ui-testing",
                "--gl-host", "schedule",
                "--gl-fixture", "focus-afternoon",
                "--gl-time", "2026-07-26T21:18:00Z",
                "--gl-time-zone", "America/Vancouver",
                "--gl-appearance", "light",
                "--gl-temporary-store",
                "/private/tmp/gentle-loop-schedule-preview",
            ],
            allowsFixtures: true
        )

        guard case let .uiTest(fixture) = configuration else {
            Issue.record("Expected an active UI-test fixture")
            return
        }
        #expect(fixture.host == .schedule)
    }

    @Test("Onboarding can host the production first-run view deterministically")
    func onboardingHostDecodes() throws {
        let configuration = try AppLaunchConfiguration.resolve(
            arguments: [
                "Gentle Loop",
                "--gl-ui-testing",
                "--gl-host", "onboarding",
                "--gl-fixture", "focus-afternoon",
                "--gl-time", "2026-07-26T21:18:00Z",
                "--gl-time-zone", "America/Vancouver",
                "--gl-appearance", "light",
                "--gl-temporary-store",
                "/private/tmp/gentle-loop-onboarding",
            ],
            allowsFixtures: true
        )

        guard case let .uiTest(fixture) = configuration else {
            Issue.record("Expected an active UI-test fixture")
            return
        }
        #expect(fixture.host == .onboarding)
    }

    @Test("An active fixture cannot use the founder's normal data store")
    func temporaryStoreIsRequired() {
        #expect(throws: UITestConfigurationError.self) {
            try AppLaunchConfiguration.resolve(
                arguments: [
                    "Gentle Loop",
                    "--gl-ui-testing",
                    "--gl-host", "today",
                    "--gl-fixture", "focus-afternoon",
                    "--gl-time", "2026-07-26T21:18:00Z",
                    "--gl-time-zone", "America/Vancouver",
                    "--gl-appearance", "light",
                ],
                allowsFixtures: true
            )
        }
    }

    @Test("Fixture storage must be a dedicated child of the system temporary root")
    func fixtureStoreMustBeEphemeral() {
        let base = [
            "Gentle Loop",
            "--gl-ui-testing",
            "--gl-host", "today",
            "--gl-fixture", "focus-afternoon",
            "--gl-time", "2026-07-26T21:18:00Z",
            "--gl-time-zone", "America/Vancouver",
            "--gl-appearance", "light",
        ]

        #expect(throws: UITestConfigurationError.self) {
            try AppLaunchConfiguration.resolve(
                arguments: base + ["--gl-temporary-store", "/"],
                allowsFixtures: true
            )
        }
        #expect(throws: UITestConfigurationError.self) {
            try AppLaunchConfiguration.resolve(
                arguments: base + [
                    "--gl-temporary-store",
                    "/Users/founder/Library/Application Support/Gentle Loop",
                ],
                allowsFixtures: true
            )
        }
    }

    @Test("Unknown and duplicate fixture values fail instead of partially applying")
    func malformedFixtureFailsAtomically() {
        let base = [
            "Gentle Loop",
            "--gl-ui-testing",
            "--gl-host", "today",
            "--gl-fixture", "focus-afternoon",
            "--gl-time", "2026-07-26T21:18:00Z",
            "--gl-time-zone", "America/Vancouver",
            "--gl-temporary-store", "/private/tmp/gentle-loop-malformed",
        ]

        #expect(throws: UITestConfigurationError.self) {
            try AppLaunchConfiguration.resolve(
                arguments: base + ["--gl-appearance", "ultraviolet"],
                allowsFixtures: true
            )
        }
        #expect(throws: UITestConfigurationError.self) {
            try AppLaunchConfiguration.resolve(
                arguments: base + [
                    "--gl-appearance", "light",
                    "--gl-host", "popover",
                ],
                allowsFixtures: true
            )
        }
    }

    @Test("Each retention action has a stable accessibility identifier")
    func retentionAccessibilityIdentifiersAreAddressable() {
        #expect(
            HistoryRetentionPolicy.allCases.map(
                AccessibilityID.insightsRetentionOption
            ) == [
                "gl.insights.retention.thirtyDays",
                "gl.insights.retention.ninetyDays",
                "gl.insights.retention.oneYear",
                "gl.insights.retention.forever",
            ]
        )
    }

}
