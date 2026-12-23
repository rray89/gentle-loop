import AppKit
import Foundation
import SwiftUI

@MainActor
protocol BreakPresentationSoundPlaying: AnyObject {
    func playOpeningSound()
}

@MainActor
final class SystemBreakPresentationSoundPlayer:
    BreakPresentationSoundPlaying
{
    func playOpeningSound() {
        _ = NSSound(
            named: NSSound.Name("Glass")
        )?.play()
    }
}

@MainActor
public final class SystemBreakPresentationMonitor {
    static let screenSaverDidStartNotification =
        Notification.Name("com.apple.screensaver.didstart")

    private let store: GentleLoopAppStore
    private let coordinator: any BreakPresentationCoordinating
    private let workspaceCenter: NotificationCenter
    private let systemCenter: NotificationCenter
    private let distributedCenter: NotificationCenter
    private let soundPlayer: any BreakPresentationSoundPlaying
    nonisolated(unsafe) private var observerTokens: [
        (center: NotificationCenter, token: NSObjectProtocol)
    ] = []
    private var isStopped = false
    private var visibilityUpdateGeneration: UInt = 0

    public convenience init(store: GentleLoopAppStore) {
        let focusManager = SystemBreakPresentationFocusManager()
        let coordinator = BreakPresentationWindowCoordinator(
            displays: { [weak store] in
                SystemBreakPresentationDisplays.current(
                    selection: store?.breakPresentationExperience
                        .displaySelection ?? .allDisplays
                )
            },
            selectionEvidence: { SystemBreakPresentationSelectionEvidence.current() },
            makeWindow: { display in
                let escapeSession = BreakPresentationEscapeSession()
                return SystemBreakPresentationWindow(
                    displayID: display.id,
                    frame: display.frame,
                    makeContent: { isControlDisplay in
                        escapeSession.update(
                            isControlDisplay: isControlDisplay
                        )
                        return AnyView(LiveBreakPresentationView(
                            store: store,
                            showsPrimaryControls: isControlDisplay,
                            escapeSession: escapeSession
                        ))
                    },
                    onEmergencyEscape: { [weak store] in
                        Task { @MainActor in
                            guard let store else {
                                return
                            }
                            let presentation =
                                store.breakPresentation()
                            if
                                let presentation,
                                !presentation.isBreakPreview
                            {
                                // Ordinary production Rest: Escape requests
                                // the confirmation card instead of ending.
                                escapeSession.handleEscape()
                            } else {
                                // A detached preview ends directly on Escape.
                                _ = await store.send(.endCurrentPhase)
                            }
                        }
                    }
                )
            },
            focusManager: focusManager,
            onPresentationUnavailable: { [weak store] in
                store?.dismissBreakPresentation()
            }
        )
        self.init(
            store: store,
            coordinator: coordinator,
            workspaceCenter: NSWorkspace.shared.notificationCenter,
            systemCenter: NotificationCenter.default,
            distributedCenter: DistributedNotificationCenter.default(),
            soundPlayer: SystemBreakPresentationSoundPlayer()
        )
    }

    init(
        store: GentleLoopAppStore,
        coordinator: any BreakPresentationCoordinating,
        workspaceCenter: NotificationCenter,
        systemCenter: NotificationCenter,
        distributedCenter: NotificationCenter,
        soundPlayer: any BreakPresentationSoundPlaying =
            SystemBreakPresentationSoundPlayer()
    ) {
        self.store = store
        self.coordinator = coordinator
        self.workspaceCenter = workspaceCenter
        self.systemCenter = systemCenter
        self.distributedCenter = distributedCenter
        self.soundPlayer = soundPlayer
        registerForNotifications()
        observePresentationState()
    }

    public func stop() {
        guard !isStopped else {
            return
        }
        isStopped = true
        removeObservers()
        if coordinator.presentedPhaseID != nil {
            coordinator.dismiss(restoreFocus: false)
        }
        visibilityUpdateGeneration &+= 1
    }

    deinit {
        for registration in observerTokens {
            registration.center.removeObserver(registration.token)
        }
    }

    private func observePresentationState() {
        guard !isStopped else {
            return
        }
        let presentation = withObservationTracking {
            (
                phaseID: store.breakPresentation()?.phaseID,
                experience: store.breakPresentationExperience
            )
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observePresentationState()
            }
        }

        if let phaseID = presentation.phaseID {
            let priorPhaseID = coordinator.presentedPhaseID
            coordinator.present(phaseID: phaseID)
            let isVisible = coordinator.presentedPhaseID == phaseID
            if
                isVisible,
                priorPhaseID != phaseID,
                presentation.experience.soundEnabled
            {
                soundPlayer.playOpeningSound()
            }
            publishVisibility(isVisible)
        } else if coordinator.presentedPhaseID != nil {
            coordinator.dismiss(restoreFocus: true)
            publishVisibility(false)
        }
    }

    private func registerForNotifications() {
        for name in [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ] {
            observe(workspaceCenter, name: name)
        }
        observe(
            distributedCenter,
            name: Notification.Name("com.apple.screenIsLocked")
        )
        observe(
            distributedCenter,
            name: Self.screenSaverDidStartNotification
        )
        observe(
            systemCenter,
            name: NSApplication.didChangeScreenParametersNotification
        )
    }

    private func observe(
        _ center: NotificationCenter,
        name: Notification.Name
    ) {
        let token = center.addObserver(
            forName: name,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let name = notification.name
            MainActor.assumeIsolated {
                self?.handle(name)
            }
        }
        observerTokens.append((center, token))
    }

    private func handle(_ name: Notification.Name) {
        guard !isStopped else {
            return
        }
        if name == NSApplication.didChangeScreenParametersNotification {
            if coordinator.presentedPhaseID != nil {
                coordinator.reconcile()
            }
            return
        }

        if coordinator.presentedPhaseID != nil {
            coordinator.dismiss(restoreFocus: false)
        }
        store.dismissBreakPresentation()
        publishVisibility(false)
    }

    private func publishVisibility(_ isVisible: Bool) {
        visibilityUpdateGeneration &+= 1
        let generation = visibilityUpdateGeneration
        Task { @MainActor [weak self, weak store] in
            guard
                let self,
                generation == self.visibilityUpdateGeneration
            else {
                return
            }
            await store?.updateBreakPresentationVisibility(isVisible)
        }
    }

    private func removeObservers() {
        let registrations = observerTokens
        observerTokens.removeAll(keepingCapacity: false)
        for registration in registrations {
            registration.center.removeObserver(registration.token)
        }
    }
}
