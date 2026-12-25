import AppKit
import Darwin
import SwiftUI

import GentleLoopCore
import GentleLoopMacUI

@main
enum GentleLoopEntry {
    @MainActor static func main() {
        #if DEBUG
        let arguments = CommandLine.arguments
        if arguments.contains("--gl-new-scheduled-rest-calendar") {
            do {
                let scope = try M3ExecutorLaunchScope.makeOwnedTestScope()
                guard let root = scope.isolatedDataRoot else { throw M3ExecutorAdmissionError.unsafeScope }
                print(root.deletingLastPathComponent().path)
            } catch {
                FileHandle.standardError.write(Data("Could not create a temporary test calendar: \(error)\n".utf8))
                Darwin.exit(EXIT_FAILURE)
            }
            return
        }
        #endif
        // One process plans and executes the calendar. The Debug acceptance
        // bundle runs the same app on its bundled temporary calendar.
        GentleLoopApp.main()
    }
}

struct GentleLoopApp: App {
    @NSApplicationDelegateAdaptor(SystemAppLifecycleMonitor.self)
    private var appLifecycleMonitor
    @State private var store: GentleLoopAppStore
    @State private var selectedDayReminder:
        SelectedDayPlanReminderCoordinator?
    @State private var selectedDayReminderPresentation:
        SelectedDayPlanReminderPresentationCoordinator?

    private let fixtureHost: UIFixtureHost?
    private let appearanceMonitor: SystemAppearanceMonitor
    private let fixtureAccessibility: FixtureAccessibilityOptions
    private let statusItemWindowRouter: StatusItemWindowRouter
    private let statusItemController: PersistentStatusItemController
    private let dockIconController: GentleLoopDockIconController
    private let runtimeMonitor: SystemDeadlinePresenceMonitor?
    private let protectionMonitor:
        SystemInterruptionProtectionMonitor?
    private let breakPresentationMonitor:
        SystemBreakPresentationMonitor?
    private let scheduledExecutor: ScheduledPlanExecutor?
    init() {
        do {
            let launchConfiguration = try AppLaunchConfiguration.resolve(
                arguments: CommandLine.arguments,
                allowsFixtures: AppBuildCapabilities.allowsFixtures
            )
            // This is before every live product constructor and all root access.
            // Release resolves a fixed per-user scope regardless of CLI arguments.
            #if DEBUG
            let executorScope = try ScheduledRestAcceptanceScope.resolve(bundle: .main)
                ?? M3ExecutorLaunchScope.resolve(arguments: CommandLine.arguments)
            #else
            let executorScope = try M3ExecutorLaunchScope.resolve(arguments: CommandLine.arguments)
            #endif
            let launchOwner: M3ProductionExecutorAdmission?
            if launchConfiguration == .live {
                guard let admitted = try M3ProductionExecutorAdmission.start(
                    scope: executorScope, construct: { $0 }
                ) else { Darwin.exit(EXIT_SUCCESS) }
                launchOwner = admitted
            } else {
                launchOwner = nil
            }
            let systemClock = SystemClockSource()
            let monitor: SystemDeadlinePresenceMonitor?
            let runtimeScheduler: ContinuousRuntimeWakeScheduler?
            let liveDataStoreURL: URL?
            let interruptionMonitor:
                SystemInterruptionProtectionMonitor?
            if launchConfiguration == .live {
                monitor = SystemDeadlinePresenceMonitor(
                    clock: systemClock.read
                )
                interruptionMonitor =
                    SystemInterruptionProtectionMonitor()
                runtimeScheduler = ContinuousRuntimeWakeScheduler()
                liveDataStoreURL = try executorScope.isolatedDataRoot ?? LiveDataStoreRoot.defaultURL()
            } else {
                monitor = nil
                interruptionMonitor = nil
                runtimeScheduler = nil
                liveDataStoreURL = nil
            }
            let bootstrap = try Self.openingData(at: liveDataStoreURL) {
                try AppBootstrap.make(
                    configuration: launchConfiguration,
                    liveClock: systemClock.read,
                    liveTimeZone: .autoupdatingCurrent,
                    liveDataStoreURL: liveDataStoreURL,
                    liveDeadlinePresence: {
                        monitor?.deadlinePresence ?? .active
                    },
                    liveObservationPresence: {
                        monitor?.observationPresence ?? .active
                    },
                    liveSystemIdleDuration: {
                        SystemInterruptionProtectionMonitor
                            .systemIdleDuration()
                    },
                    liveProtectionInputs: {
                        interruptionMonitor?.inputs()
                            ?? InterruptionProtectionInputs(
                                frontmostBundleIdentifier: nil,
                                conditionalContext: nil
                            )
                    },
                    liveProtectionApplications: {
                        interruptionMonitor?.runningApplications() ?? []
                    },
                    liveScheduleNotificationScheduler:
                        launchConfiguration == .live
                            ? SystemScheduleNotificationScheduler()
                            : nil,
                    liveRuntimeScheduler: runtimeScheduler,
                    // Only an ordinary live launch reads and writes the
                    // device-local icon preference; fixtures and the Debug
                    // acceptance root stay volatile.
                    liveIconPreference: launchConfiguration == .live
                        ? GentleLoopIconPreference.live()
                        : nil,
                    makeID: UUID.init
                )
            }
            _store = State(initialValue: bootstrap.store)
            appearanceMonitor = SystemAppearanceMonitor(
                store: bootstrap.store,
                fixtureAppearance: bootstrap.host == nil
                    ? nil : bootstrap.appearance
            )
            // A live launch executes the plan itself (below); the legacy
            // plan-block reminders run only in fixtures.
            let reminder = launchConfiguration == .live ? nil : bootstrap.store.planCommandService.map {
                SelectedDayPlanReminderCoordinator(
                    planService: $0,
                    timeZone: bootstrap.store.selectedPlanTimeZone,
                    occurrenceStore: bootstrap.reminderOccurrenceStore
                        ?? bootstrap.store.dataStoreURL.map {
                        FileSelectedDayPlanReminderOccurrenceStore(
                            rootURL: $0.appending(
                                path: "selected-day-reminder-occurrences-v1",
                                directoryHint: .isDirectory
                            )
                        )
                    },
                    clock: { bootstrap.store.currentDate() },
                    occurrenceTiming: bootstrap.store.selectedPlanOccurrenceTiming
                )
            }
            let reminderPresentation = reminder.map {
                SelectedDayPlanReminderPresentationCoordinator(reminder: $0)
            }
            bootstrap.store.registerHistoryReminder(reminder)
            _selectedDayReminder = State(initialValue: reminder)
            _selectedDayReminderPresentation = State(
                initialValue: reminderPresentation
            )
            let statusItemWindowRouter = StatusItemWindowRouter()
            let executionStatus = ExecutionStatusBox()
            self.statusItemWindowRouter = statusItemWindowRouter
            let statusItemController = PersistentStatusItemController(
                accessibilityIdentifier: AccessibilityID.statusItem,
                accessibilityLabel: GentleLoopLocalization.appName(),
                label: {
                    AnyView(LiveMenuBarStatusLabel(
                        store: bootstrap.store
                    ))
                },
                content: {
                    AnyView(
                        StatusMenuContent(
                            store: bootstrap.store,
                            windowRouter: statusItemWindowRouter,
                            executionStatus: executionStatus
                        )
                        .fixtureAccessibility(
                            bootstrap.host == nil
                                ? nil
                                : bootstrap.accessibility
                        )
                    )
                }
            )
            self.statusItemController = statusItemController
            let dockIconController = GentleLoopDockIconController(
                preference: bootstrap.store.iconPreference
            )
            self.dockIconController = dockIconController
            fixtureHost = bootstrap.host
            fixtureAccessibility = bootstrap.accessibility
            runtimeMonitor = monitor
            protectionMonitor = interruptionMonitor
            let presentationMonitor =
                launchConfiguration == .live
                    ? SystemBreakPresentationMonitor(
                        store: bootstrap.store
                    )
                    : nil
            breakPresentationMonitor = presentationMonitor
            monitor?.onPresenceBoundary = {
                [weak store = bootstrap.store] boundary in
                await store?.synchronizePresenceBoundary(boundary)
            }
            interruptionMonitor?.onContextChanged = {
                [weak store = bootstrap.store] in
                await store?.synchronizeRuntime()
            }
            // Created after the presence callbacks above, which it chains.
            let executor: ScheduledPlanExecutor? = {
                guard launchConfiguration == .live, let launchOwner, let monitor, let runtimeScheduler else { return nil }
                return ScheduledPlanExecutor(store: bootstrap.store, scope: executorScope, executor: launchOwner,
                    presence: monitor, scheduler: runtimeScheduler, presenter: ScheduledPromptPanelPresenter(),
                    clock: { systemClock.read() })
            }()
            executor?.openDestination = { action in
                statusItemWindowRouter.perform(action == .finishSetup ? .openOnboarding : .openToday)
            }
            executionStatus.source = executor?.statusSource
            executionStatus.restPresentation = executor?.restPresentation
            // Read the plan once now, so the first panel opens on it.
            bootstrap.store.schedulePanelPlanRead()
            scheduledExecutor = executor
            if let executor {
                let notifications = ScheduledPromptNotifications()
                executor.promptNotifications = notifications
                bootstrap.store.promptNotifications = notifications
                appLifecycleMonitor.onScheduledPromptResponse = {
                    notifications.respond(requestIdentifier: $0, actionIdentifier: $1)
                }
                Task { await notifications.refresh() }
                NotificationCenter.default.addObserver(
                    forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
                ) { [weak executor] _ in
                    MainActor.assumeIsolated { executor?.displaysChanged() }
                }
            }
            appLifecycleMonitor.onTerminationRequested = {
                bootstrap.store.beginOrderlySubmissionDrain()
                GentleLoopSettingsAutosaveShutdown.stopAcceptingSubmissions()
                statusItemController.uninstall()
                dockIconController.stop()
                presentationMonitor?.stop()
                reminder?.stop()
                reminderPresentation?.stop()
            }
            appLifecycleMonitor.onOrderlyShutdown = {
                [weak store = bootstrap.store] in
                await GentleLoopSettingsAutosaveShutdown.flushAndWait()
                await store?.prepareForOrderlyShutdown()
            }
            appLifecycleMonitor.onDidFinishLaunching = {
                statusItemController.install()
                dockIconController.start()
                launchOwner?.readyToActivate {
                    NSApp.activate(ignoringOtherApps: true)
                    statusItemWindowRouter.perform(.openToday)
                }
            }
            appLifecycleMonitor.onSelectedDayReminderAction = { action, transitionIdentifier in
                reminder?.respond(action, matching: transitionIdentifier)
            }
            if monitor != nil {
                Task { @MainActor in
                    guard
                        await bootstrap.store
                            .completePendingResetRecovery()
                    else {
                        return
                    }
                    await bootstrap.store.startRuntime()
                    reminder?.start()
                    reminderPresentation?.start()
                    executor?.start()
                }
            } else {
                reminder?.start()
                reminderPresentation?.start()
            }
        } catch is M3ExecutorAdmissionError {
            // Control-channel refusal is not evidence of data corruption. Do not
            // initialize product UI or storm alerts when identity is uncertain.
            FileHandle.standardError.write(Data("Gentle Loop launch refused: existing executor could not be verified or activated.\n".utf8))
            Darwin.exit(EXIT_FAILURE)
        } catch {
            // Data that cannot be opened is handled in `openingData`. What
            // reaches here failed before the data was touched.
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "Gentle Loop could not start"
            alert.informativeText = "Your data has not been opened or changed."
            alert.addButton(withTitle: "Quit")
            alert.runModal()
            Darwin.exit(EXIT_FAILURE)
        }
    }

    /// Opens the data, and stays on the blocked launch until it opens or the
    /// person quits. A failed attempt closes what it opened, so trying again
    /// runs the same checks from the start.
    ///
    /// An alert shown this early leaves the app without working windows, panel
    /// or prompt cards, so once the data opens the app opens afresh.
    private static func openingData(
        at dataStoreURL: URL?,
        _ open: () throws -> AppBootstrap
    ) throws -> AppBootstrap {
        guard let dataStoreURL else { return try open() }
        var isRetry = false
        while true {
            do {
                let bootstrap = try open()
                guard isRetry else { return bootstrap }
                reopenAfterExit()
            } catch StorageRootAdmissionError.incompleteFirstSetup {
                presentInterruptedSetup(dataStoreURL: dataStoreURL)
                Darwin.exit(EXIT_FAILURE)
            } catch {
                guard retriesBlockedLaunch(
                    error: error, dataStoreURL: dataStoreURL, isRetry: isRetry
                ) else { Darwin.exit(EXIT_FAILURE) }
                isRetry = true
            }
        }
    }

    /// Quits, and opens this same app again once this process has gone: until
    /// then it holds the data.
    private static func reopenAfterExit() -> Never {
        let helper = Process()
        helper.executableURL = URL(filePath: "/bin/sh")
        helper.arguments = [
            "-c",
            #"while /bin/kill -0 "$0" 2>/dev/null; do /bin/sleep 0.1; done; exec /usr/bin/open -n "$@""#,
            String(ProcessInfo.processInfo.processIdentifier),
            Bundle.main.bundleURL.path, "--args",
        ] + CommandLine.arguments.dropFirst()
        do { try helper.run() } catch {
            let alert = NSAlert()
            alert.messageText = "Your data can be opened again"
            alert.informativeText = "Quit and open Gentle Loop again to continue."
            alert.addButton(withTitle: "Quit")
            alert.runModal()
        }
        Darwin.exit(EXIT_SUCCESS)
    }

    private static func presentInterruptedSetup(dataStoreURL: URL) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Gentle Loop’s first setup was interrupted"
        alert.informativeText = """
            To start again, quit Gentle Loop and move the entire folder shown below to a safe location in Finder. Keep it in case you need its contents. Open Gentle Loop again to create a fresh data folder.

            \(dataStoreURL.path)
            """
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Show Folder in Finder and Quit")
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([dataStoreURL])
        }
    }

    /// True to try again, false to quit.
    private static func retriesBlockedLaunch(
        error: any Error, dataStoreURL: URL, isRetry: Bool
    ) -> Bool {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String ?? "unknown"
        let report = BlockedLaunchReport(
            error: error,
            dataRootURL: dataStoreURL,
            now: Date(),
            timeZone: .autoupdatingCurrent,
            appVersion: "\(version) (\(build))",
            systemVersion: ProcessInfo.processInfo.operatingSystemVersionString
        )
        var note = isRetry ? "Tried again. The data still cannot be opened safely." : nil
        while true {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = BlockedLaunchReport.title
            alert.informativeText = [note, report.message]
                .compactMap { $0 }.joined(separator: "\n\n")
            alert.addButton(withTitle: "Try Again")
            alert.addButton(withTitle: "Save Diagnostics…")
            alert.addButton(withTitle: "Quit").keyEquivalent = "\u{1b}"
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                return true
            case .alertSecondButtonReturn:
                note = saveDiagnostics(report)
            default:
                return false
            }
        }
    }

    /// What to say about the save, or nil when the person cancelled it.
    private static func saveDiagnostics(_ report: BlockedLaunchReport) -> String? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = BlockedLaunchReport.diagnosticsFilename
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            try Data(report.diagnostics.utf8).write(to: url, options: .atomic)
            return "Diagnostics saved as \(url.lastPathComponent)."
        } catch {
            return "The diagnostics could not be saved."
        }
    }

    var body: some Scene {
        Window(
            GentleLoopLocalization.string("onboarding.window.title"),
            id: "onboarding"
        ) {
            OnboardingSceneContent(store: store)
                .statusItemSceneRouting(statusItemWindowRouter)
                .fixtureAccessibility(
                    fixtureHost == nil ? nil : fixtureAccessibility
                )
        }
        .defaultSize(width: 960, height: 700)
        .windowResizability(.contentSize)
        // macOS must not restore setup on its own. After an unclean exit, a
        // restored setup window reopened at Ready although setup had finished;
        // launch now follows the stored progress. The Window menu can still
        // open setup by hand.
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(
            fixtureHost == nil && !store.onboardingProgress.isCompleted
                ? .presented
                : .suppressed
        )

        Window(
            GentleLoopLocalization.appName(),
            id: AppPresentationPolicy.Window.main.rawValue
        ) {
            TodaySceneContent(
                store: store,
                selectedDayReminder: selectedDayReminder,
                initialDestination: AppPresentationPolicy
                    .mainWindowInitialDestination(
                        fixtureHost: fixtureHost
                    ),
                scheduledExecutor: scheduledExecutor
            )
            .statusItemSceneRouting(statusItemWindowRouter)
            .fixtureAccessibility(
                fixtureHost == nil ? nil : fixtureAccessibility
            )
        }
        .defaultSize(width: 1_080, height: 720)
        .defaultLaunchBehavior(
            AppPresentationPolicy.mainWindowLaunchBehavior(
                isOnboardingComplete: store.onboardingProgress.isCompleted,
                fixtureHost: fixtureHost
            ).sceneBehavior
        )

        Window(
            GentleLoopLocalization.string("window.fixture.title"),
            id: "fixture"
        ) {
            Group {
                if fixtureHost == .popover {
                    StatusMenuContent(
                        store: store,
                        windowRouter: statusItemWindowRouter,
                        executionStatus: ExecutionStatusBox()
                    )
                } else if fixtureHost == .onboarding {
                    OnboardingView(store: store)
                } else if fixtureHost == .today {
                    TodaySceneContent(
                        store: store,
                        selectedDayReminder: selectedDayReminder
                    )
                } else if fixtureHost == .insights {
                    TodaySceneContent(
                        store: store,
                        selectedDayReminder: selectedDayReminder,
                        initialDestination: .insights
                    )
                } else if fixtureHost == .breakPresentation {
                    LiveBreakPresentationView(
                        store: store,
                        showsPrimaryControls: true
                    )
                } else {
                    EmptyView()
                }
            }
            .statusItemSceneRouting(statusItemWindowRouter)
            .fixtureAccessibility(
                fixtureHost == nil ? nil : fixtureAccessibility
            )
            .onAppear {
                if fixtureHost != nil {
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
        }
        .defaultSize(
            width: fixtureHost == .popover
                ? 350
                : 1_080,
            height: fixtureHost == .popover ? 440 : 760
        )
        // Outside UI tests this window is empty, so the Window menu must
        // not offer it.
        .commandsRemoved()
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(
            fixtureHost == nil || fixtureHost == .schedule
                ? .suppressed
                : .presented
        )

        Window(
            GentleLoopLocalization.string("settings.title"),
            id: "settings"
        ) {
            GentleLoopSettingsView(store: store)
                .statusItemSceneRouting(statusItemWindowRouter)
                .fixtureAccessibility(
                    fixtureHost == nil ? nil : fixtureAccessibility
                )
        }
        .defaultSize(
            width: GentleLoopSettingsWindowMetrics
                .defaultContentSize.width,
            height: GentleLoopSettingsWindowMetrics
                .defaultContentSize.height
        )
        .windowResizability(.contentMinSize)
        .defaultLaunchBehavior(.suppressed)
        // Keep SwiftUI's default restoration behavior so the settings
        // window remembers its size and position across launches.
        .commands {
            GentleLoopSettingsCommands()
            #if DEBUG
            TemporalLabCommands()
            #endif
        }

        #if DEBUG
        Window("TEMPORAL LAB", id: "temporal-lab") {
            TemporalLabWindow()
        }
        .defaultSize(width: 980, height: 860)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        #endif
    }

}

@MainActor
private final class StatusItemWindowRouter {
    private var performEffect: ((PlatformEffect) -> Void)?
    private var pendingOpenToday = false

    func install(_ performEffect: @escaping (PlatformEffect) -> Void) {
        self.performEffect = performEffect
        if pendingOpenToday {
            pendingOpenToday = false
            performEffect(.openToday)
        }
    }

    func perform(_ effect: PlatformEffect) {
        if let performEffect { performEffect(effect) }
        else if effect == .openToday { pendingOpenToday = true }
    }
}

private struct StatusItemSceneBridge: View {
    let router: StatusItemWindowRouter

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onAppear {
                router.install(perform)
            }
    }

    private func perform(_ effect: PlatformEffect) {
        switch effect {
        case .openToday:
            if !GentleLoopPrimaryWindowActivation
                .activateExistingPrimaryWindow()
            {
                open(AppPresentationPolicy.window(for: effect))
            }
        case .openOnboarding, .openSettings:
            open(AppPresentationPolicy.window(for: effect))
        case .terminate:
            break
        }
    }

    private func open(_ window: AppPresentationPolicy.Window?) {
        guard let window else {
            return
        }
        openWindow(id: window.rawValue)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private extension View {
    func statusItemSceneRouting(
        _ router: StatusItemWindowRouter
    ) -> some View {
        background(StatusItemSceneBridge(router: router))
    }

    func fixtureAccessibility(
        _ options: FixtureAccessibilityOptions?
    ) -> some View {
        environment(
            \.gentleLoopReduceMotionOverride,
            options?.reduceMotion
        )
        .environment(
            \.gentleLoopReduceTransparencyOverride,
            options?.reduceTransparency
        )
        .environment(
            \.gentleLoopIncreaseContrastOverride,
            options?.increaseContrast
        )
    }
}

/// Lets the status item content, built before the executor, read its status.
@MainActor private final class ExecutionStatusBox {
    var source: ScheduleExecutionStatusSource?
    var restPresentation: ScheduledRestPresentationController?
}

private struct StatusMenuContent: View {
    let store: GentleLoopAppStore
    let windowRouter: StatusItemWindowRouter
    let executionStatus: ExecutionStatusBox

    var body: some View {
        // Re-read while open: a scheduled block's countdown has no legacy
        // runtime wake behind it.
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            let date = store.currentDate()
            StatusPopoverView(
                state: store.status(),
                ambientSnapshot: store.ambient(at: date),
                send: send,
                remindersPause: executionStatus.source == nil ? nil : store.remindersPause,
                executionStatus: executionStatus.source,
                restPresentation: executionStatus.restPresentation,
                planOutlook: store.planOutlook()
            )
        }
        // Opening the panel picks up plan edits made elsewhere (the plan
        // CLI) without waiting for the minute to pass.
        .onAppear { store.schedulePanelPlanRead() }
    }

    private func send(_ action: AppAction) {
        Task { @MainActor in
            perform(
                await GentleLoopAutosaveAwareActionDispatcher.send(
                    action,
                    sendToStore: store.send
                )
            )
        }
    }

    private func perform(_ effects: [PlatformEffect]) {
        for effect in effects {
            switch effect {
            case .openToday, .openOnboarding, .openSettings:
                windowRouter.perform(effect)
            case .terminate:
                NSApplication.shared.terminate(nil)
            }
        }
    }
}

/// The normal setup window. Once Finish Setup has saved, it opens or raises
/// the main window from its own scene, so a new user is not left at the
/// menu bar. The Debug fixture host keeps its plain dismissal.
private struct OnboardingSceneContent: View {
    let store: GentleLoopAppStore

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        OnboardingView(store: store, onFinish: openPrimaryWindow)
    }

    private func openPrimaryWindow() {
        guard
            !GentleLoopPrimaryWindowActivation
                .activateExistingPrimaryWindow()
        else {
            return
        }
        openWindow(id: AppPresentationPolicy.Window.main.rawValue)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct TodaySceneContent: View {
    let store: GentleLoopAppStore
    let selectedDayReminder: SelectedDayPlanReminderCoordinator?
    let initialDestination: MainNavigationDestination
    let scheduledExecutor: ScheduledPlanExecutor?

    init(
        store: GentleLoopAppStore,
        selectedDayReminder: SelectedDayPlanReminderCoordinator? = nil,
        initialDestination: MainNavigationDestination = .today,
        scheduledExecutor: ScheduledPlanExecutor? = nil
    ) {
        self.store = store
        self.selectedDayReminder = selectedDayReminder
        self.initialDestination = initialDestination
        self.scheduledExecutor = scheduledExecutor
    }

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            TodayWindowView(
                state: store.today(),
                insightsState: {
                    store.insights()
                },
                historyCSV: {
                    store.historyCSV()
                },
                configuration: store.configuration,
                send: send,
                saveConfiguration: { configuration in
                    try await store.updateConfiguration(configuration)
                },
                reloadConfiguration: {
                    try await store.reloadConfigurationFromPersistence()
                },
                adoptCommittedConfiguration: { committed in
                    _ = await store.adoptCommittedWorkdayConfiguration(committed)
                },
                planCommandService: store.planCommandService,
                futureWorkdayService: store.futureWorkdayService,
                selectedDayReminder: selectedDayReminder,
                planTimeZone: store.planTimeZoneResolution?.displayTimeZone,
                refreshPlanAuthority: { store.refreshPlanAuthority() },
                scheduleInitialDate: store.scheduleInitialDate(),
                scheduleClock: { store.currentDate() },
                initialDestination: initialDestination,
                onScheduleChanged: {
                    scheduledExecutor?.calendarMayHaveChanged()
                    store.schedulePanelPlanRead()
                },
                executionStatus: scheduledExecutor?.statusSource,
                remindersPause: scheduledExecutor == nil ? nil : store.remindersPause,
                scheduledExecutor: scheduledExecutor
            )
        }
        // Read in this body, outside the one-minute timeline, so a new
        // icon choice redraws the open window's header immediately.
        .gentleLoopIconStyle(from: store.iconPreference)
    }

    private func send(_ action: AppAction) {
        Task { @MainActor in
            for effect in await store.send(action) {
                switch effect {
                case .openToday:
                    break
                case .openOnboarding, .openSettings:
                    guard let window = AppPresentationPolicy.window(
                        for: effect
                    ) else {
                        continue
                    }
                    openWindow(id: window.rawValue)
                    NSApp.activate(ignoringOtherApps: true)
                case .terminate:
                    NSApplication.shared.terminate(nil)
                }
            }
        }
    }
}

private extension AppPresentationPolicy.LaunchBehavior {
    var sceneBehavior: SceneLaunchBehavior {
        switch self {
        case .presented:
            .presented
        case .suppressed:
            .suppressed
        }
    }
}

private struct GentleLoopSettingsCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button(GentleLoopLocalization.string("popover.open_settings")) {
                openWindow(id: "settings")
                NSApp.activate(ignoringOtherApps: true)
            }
            .keyboardShortcut(",", modifiers: .command)
        }
    }
}

private struct LiveMenuBarStatusLabel: View {
    let store: GentleLoopAppStore

    var body: some View {
        // A scheduled block's countdown has no legacy runtime wake behind it:
        // re-read the status every 30 seconds so the minutes stay current.
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            MenuBarStatusLabel(state: store.status())
                .gentleLoopIconStyle(from: store.iconPreference)
        }
    }
}

private struct MenuBarStatusLabel: View {
    let state: StatusPopoverViewState

    var body: some View {
        HStack(spacing: 4) {
            // One mark: idle shape, or actual phase progress on its circle.
            GentleLoopStatusMarkView(progress: state.phaseProgress)

            Text(compactStatus)
                .font(.caption)
                .monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            GentleLoopLocalization.appName()
        )
        .accessibilityValue(accessibilityValue)
        .accessibilityIdentifier(AccessibilityID.statusItem)
    }

    private var compactStatus: String {
        switch state.phase {
        case .focus:
            GentleLoopLocalization.compactRemainingMinutes(
                phaseKey: "phase.focus",
                minutes: state.remainingMinutes
            )
        case .focusPending:
            GentleLoopLocalization.compactRemainingMinutes(
                phaseKey: "phase.focus_pending",
                minutes: state.remainingMinutes
            )
        case .breakPending:
            GentleLoopLocalization.compactRemainingMinutes(
                phaseKey: "phase.break_pending",
                minutes: state.remainingMinutes
            )
        case .rest:
            GentleLoopLocalization.compactRemainingMinutes(
                phaseKey: "phase.rest",
                minutes: state.remainingMinutes
            )
        case .paused:
            GentleLoopLocalization.string("phase.paused")
        case .ready:
            GentleLoopLocalization.string("phase.ready")
        }
    }

    private var accessibilityValue: String {
        switch state.phase {
        case .focus:
            GentleLoopLocalization.accessibilityRemainingMinutes(
                phaseKey: "phase.focus",
                minutes: state.remainingMinutes
            )
        case .focusPending:
            GentleLoopLocalization.accessibilityRemainingMinutes(
                phaseKey: "phase.focus_pending",
                minutes: state.remainingMinutes
            )
        case .breakPending:
            GentleLoopLocalization.accessibilityRemainingMinutes(
                phaseKey: "phase.break_pending",
                minutes: state.remainingMinutes
            )
        case .rest:
            GentleLoopLocalization.accessibilityRemainingMinutes(
                phaseKey: "phase.rest",
                minutes: state.remainingMinutes
            )
        case .paused:
            GentleLoopLocalization.string("phase.reminders_paused")
        case .ready:
            GentleLoopLocalization.string("phase.ready")
        }
    }
}
