#if DEBUG
import Foundation
import Observation
import SwiftUI

import GentleLoopCore
import GentleLoopDesign

enum M3RestPresentationLabMode: Equatable {
    case offScreen
    case onScreen

    var title: String {
        switch self {
        case .offScreen: "Off-screen Rest · Break Screen shown"
        case .onScreen: "On-screen Rest · Break Screen hidden"
        }
    }
}

enum M3RestPresentationLabEscapeRoute {
    static func isActive(
        fixtureVisible: Bool,
        previewFocused: Bool,
        previewControlFocused: Bool,
        restActive: Bool,
        mode: M3RestPresentationLabMode
    ) -> Bool {
        fixtureVisible
            && (previewFocused || previewControlFocused)
            && restActive
            && mode == .offScreen
    }
}

enum M3RestPresentationLabEntry: Equatable {
    case scheduledRest
    case restNow
    case recoveredRest
    case trackingEndRest

    var title: String {
        switch self {
        case .scheduledRest: "Scheduled Rest · starts Off-screen"
        case .restNow: "Rest Now · starts Off-screen"
        case .recoveredRest: "Recovery Rest fixture · starts On-screen"
        case .trackingEndRest: "Tracking-end Rest · only legal extensions"
        }
    }

    var initialMode: M3RestPresentationLabMode {
        self == .recoveredRest ? .onScreen : .offScreen
    }
}

/// A private A12 caller around the accepted production Rest view and the A11
/// runtime action service. Presentation lives here; the runtime owns Actuals.
@MainActor
@Observable
final class M3RestPresentationLabSession {
    let entry: M3RestPresentationLabEntry
    let storePath: String
    let actionSession: M3ManualActionsLabSession

    private(set) var mode: M3RestPresentationLabMode
    private(set) var now: Date
    private(set) var lastWallTimeSample: Date
    private(set) var isClosed = false
    private(set) var availableExtensionMinutes: [Int] = []
    private(set) var extensionProgress: M3RestExtensionProgress?
    private(set) var nextBoundaryAt: Date?
    private(set) var presentationMetadataProjectionCount = 0
    private(set) var runtimeBoundaryStepCount = 0

    private init(
        entry: M3RestPresentationLabEntry,
        actionSession: M3ManualActionsLabSession
    ) {
        self.entry = entry
        self.actionSession = actionSession
        storePath = actionSession.storePath
        mode = entry.initialMode
        now = actionSession.now
        lastWallTimeSample = Date()
        refreshPresentationMetadata()
    }

    static func open(
        _ entry: M3RestPresentationLabEntry
    ) throws -> M3RestPresentationLabSession {
        let actionSession = try M3ManualActionsLabSession.openIsolated()
        do {
            try prepareRest(in: actionSession, for: entry)
            guard actionSession.currentActual?.kind == .rest else {
                throw M3RuntimeActionServiceError.unsupportedScenario
            }
            return M3RestPresentationLabSession(
                entry: entry,
                actionSession: actionSession
            )
        } catch {
            actionSession.close()
            throw error
        }
    }

    var currentActual: M3ActualInterval? {
        actionSession.currentActual
    }

    var currentExecutionID: UUID? {
        currentActual?.executionID
    }

    var isRestActive: Bool {
        currentActual?.kind == .rest
    }

    var remainingSeconds: Int {
        guard isRestActive, let nextBoundaryAt else { return 0 }
        return Int(max(0, ceil(nextBoundaryAt.timeIntervalSince(now))))
    }

    var breakViewState: BreakPresentationViewState? {
        guard let currentActual, currentActual.kind == .rest else {
            return nil
        }
        return BreakPresentationViewState(
            phaseID: currentActual.executionID,
            remainingSeconds: remainingSeconds,
            guidance: .lookFartherAway,
            extensionOptionsMinutes: availableExtensionMinutes,
            isExtended: (extensionProgress?.totalSeconds ?? 0) > 0,
            ambientSnapshot: AmbientSnapshotResolver.resolve(
                at: now,
                timeZone: M3ManualActionLabScenario.timeZone
            )
        )
    }

    var plannedBlockCount: Int {
        actionSession.snapshot.plannedOccurrences.count
    }

    var actualIntervalCount: Int {
        actionSession.executionHistory.count
    }

    var isExtended: Bool {
        (extensionProgress?.totalSeconds ?? 0) > 0
    }

    var presentationStatusTitle: String {
        isRestActive ? mode.title : "No active Rest · Break Screen not presented"
    }

    func title(for actual: M3ActualInterval) -> String {
        actionSession.title(for: actual)
    }

    func showOnScreenRest() {
        guard isRestActive else { return }
        mode = .onScreen
    }

    func showBreakScreen() {
        guard isRestActive else { return }
        mode = .offScreen
    }

    func extendRest(minutes: Int) throws {
        try refreshFromTimestamp(at: Date())
        guard isRestActive,
              availableExtensionMinutes.contains(minutes) else {
            throw M3RuntimeActionServiceError.invalidAction
        }
        try actionSession.extendRest(bySeconds: minutes * 60)
        now = actionSession.now
        refreshPresentationMetadata()
    }

    func focusNow() throws {
        try refreshFromTimestamp(at: Date())
        guard isRestActive else {
            throw M3RuntimeActionServiceError.invalidAction
        }
        try actionSession.startFocusNow()
        now = actionSession.now
        refreshPresentationMetadata()
    }

    func refreshFromTimestamp(at timestamp: Date) throws {
        guard !isClosed, isRestActive,
              timestamp.timeIntervalSinceReferenceDate.isFinite else { return }
        let elapsed = timestamp.timeIntervalSince(lastWallTimeSample)
        guard elapsed.isFinite, elapsed > 0 else { return }
        try advanceClock(to: now.addingTimeInterval(elapsed))
        lastWallTimeSample = timestamp
    }

    func advanceClock(seconds: TimeInterval) throws {
        guard isRestActive, seconds.isFinite, seconds > 0 else { return }
        try advanceClock(to: now.addingTimeInterval(seconds))
        lastWallTimeSample = Date()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        actionSession.close()
    }

    private func advanceClock(to requestedTarget: Date) throws {
        let target = min(requestedTarget, M3ManualActionLabScenario.workdayEnd)
        guard target > now else { return }

        let previousExecutionID = currentExecutionID
        let crossesRuntimeBoundary = nextBoundaryAt.map {
            $0 > now && $0 <= target
        } == true
        if crossesRuntimeBoundary {
            runtimeBoundaryStepCount += 1
            try actionSession.stepClock(seconds: target.timeIntervalSince(now))
            now = actionSession.now
            refreshPresentationMetadata()

            if let currentActual,
               currentActual.kind == .rest,
               currentActual.executionID != previousExecutionID {
                // Keep presentation mode within one execution; a new scheduled
                // Rest uses the normal Off-screen entry default.
                mode = .offScreen
            }
        } else {
            // Between known schedule/extension boundaries, the Lab clock can
            // advance without asking the A11 service or repository for state.
            actionSession.clock.jump(to: target)
            now = target
        }
    }

    private func refreshPresentationMetadata() {
        let snapshot = actionSession.snapshot
        presentationMetadataProjectionCount += 1

        let current = snapshot.actualIntervals.first { $0.endedAt == nil }
        let workdayEnd = current?.workdaySnapshot?.endsAt
            ?? M3ManualActionLabScenario.workdayEnd
        guard let current,
              current.kind == .rest,
              let workday = current.workdaySnapshot,
              let baseEndAt = baseRestEnd(for: current, in: snapshot) else {
            extensionProgress = nil
            availableExtensionMinutes = []
            nextBoundaryAt = nextScheduleBoundary(
                after: now,
                in: snapshot,
                workdayEnd: workdayEnd
            )
            return
        }

        let progress = try? M3RestExtensionLedger.progress(
            for: current.executionID,
            in: snapshot.actionEvents
        )
        let totalSeconds = progress?.totalSeconds ?? 0
        let effectiveEndAt = progress?.effectiveEndAt ?? baseEndAt
        extensionProgress = progress
        availableExtensionMinutes = [1, 5].filter { minutes in
            let addedSeconds = minutes * 60
            return now < effectiveEndAt
                && addedSeconds <= M3RestExtensionCommand.maximumTotalSeconds - totalSeconds
                && baseEndAt.addingTimeInterval(
                    TimeInterval(totalSeconds + addedSeconds)
                ) <= workday.endsAt
        }
        nextBoundaryAt = effectiveEndAt > now
            ? effectiveEndAt
            : nextScheduleBoundary(after: now, in: snapshot, workdayEnd: workday.endsAt)
    }

    private func baseRestEnd(
        for actual: M3ActualInterval,
        in snapshot: M3DataSnapshot
    ) -> Date? {
        guard let workday = actual.workdaySnapshot else { return nil }
        if let occurrenceID = actual.plannedOccurrenceID {
            return snapshot.plannedOccurrences.first {
                $0.occurrenceID == occurrenceID
                    && $0.kind == .rest
                    && $0.dateKey == workday.localDayKey
            }?.endsAt
        }
        return snapshot.plannedOccurrences
            .filter {
                $0.dateKey == workday.localDayKey
                    && $0.startsAt > actual.startedAt
            }
            .map(\.startsAt)
            .min() ?? workday.endsAt
    }

    private func nextScheduleBoundary(
        after date: Date,
        in snapshot: M3DataSnapshot,
        workdayEnd: Date
    ) -> Date? {
        (
            snapshot.plannedOccurrences.flatMap { [$0.startsAt, $0.endsAt] }
                + [workdayEnd]
        )
        .filter { $0 > date }
        .min()
    }

    private static func prepareRest(
        in session: M3ManualActionsLabSession,
        for entry: M3RestPresentationLabEntry
    ) throws {
        switch entry {
        case .scheduledRest, .recoveredRest:
            try session.startFocusNow()
            // Avoid attempting to close a zero-duration Rest at its start boundary.
            try session.stepClock(seconds: 10 * 60 + 1)
        case .restNow:
            try session.startRestNow()
            try session.stepClock(seconds: 1)
        case .trackingEndRest:
            try session.startFocusNow()
            try session.stepClock(seconds: 38 * 60 + 1)
        }
    }
}

@MainActor
struct M3RestPresentationLabPanel: View {
    @Environment(\.scenePhase) private var scenePhase

    @State private var session: M3RestPresentationLabSession?
    @State private var escapeSession = BreakPresentationEscapeSession()
    @State private var errorMessage: String?
    @State private var isVisibleInScrollView = false

    private var shouldRefreshLivePresentation: Bool {
        isVisibleInScrollView
            && scenePhase == .active
            && session?.isRestActive == true
    }

    var body: some View {
        GroupBox("A12 · Rest Presentation Modes") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Inline Lab preview only. It reuses the accepted Break Screen view with a private A11 action service and repository; it does not show a system overlay or production Menu Bar entry.")
                    .font(.callout)

                fixtureLoaders

                if let session {
                    fixture(session)
                } else {
                    Text("Load a fixture to start the isolated A12 caller.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("temporal-lab.a12-error")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
        .accessibilityIdentifier("temporal-lab.a12-panel")
        .onScrollVisibilityChange(threshold: 0.1) { isVisible in
            isVisibleInScrollView = isVisible
            if isVisible && scenePhase == .active {
                refreshSessionFromTimestamp()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && isVisibleInScrollView {
                refreshSessionFromTimestamp()
            }
        }
        .task(id: shouldRefreshLivePresentation) {
            await refreshVisibleCountdown()
        }
        .onDisappear {
            if scenePhase != .active {
                closeRun()
            }
        }
    }

    private var fixtureLoaders: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                loadButton("Load scheduled Rest", entry: .scheduledRest, id: "scheduled")
                loadButton("Load Rest Now", entry: .restNow, id: "rest-now")
                loadButton("Load recovery Rest", entry: .recoveredRest, id: "recovery")
                loadButton("Load tracking-end Rest", entry: .trackingEndRest, id: "tracking-end")
            }
            VStack(alignment: .leading, spacing: 8) {
                loadButton("Load scheduled Rest", entry: .scheduledRest, id: "scheduled")
                loadButton("Load Rest Now", entry: .restNow, id: "rest-now")
                loadButton("Load recovery Rest", entry: .recoveredRest, id: "recovery")
                loadButton("Load tracking-end Rest", entry: .trackingEndRest, id: "tracking-end")
            }
        }
    }

    private func loadButton(
        _ title: String,
        entry: M3RestPresentationLabEntry,
        id: String
    ) -> some View {
        Button(title) { load(entry) }
            .accessibilityIdentifier("temporal-lab.a12-load-\(id)")
    }

    private func fixture(
        _ session: M3RestPresentationLabSession
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(session.entry.title)
                .font(.headline)

            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                GridRow {
                    Text("Current Actual").foregroundStyle(.secondary)
                    Text(currentSummary(session))
                        .accessibilityIdentifier("temporal-lab.a12-current")
                }
                GridRow {
                    Text("Rest extension").foregroundStyle(.secondary)
                    Text(extensionSummary(session))
                        .monospacedDigit()
                        .accessibilityIdentifier("temporal-lab.a12-extension")
                }
            }
            .font(.callout)

            M3RestPresentationLabLivePreview(
                session: session,
                escapeSession: escapeSession,
                isFixtureVisible: isVisibleInScrollView && scenePhase == .active,
                onAction: { send($0, to: session) },
                onSwitchToOnScreen: {
                    session.showOnScreenRest()
                    escapeSession.cancelConfirmation()
                    errorMessage = nil
                },
                onShowBreakScreen: {
                    session.showBreakScreen()
                    escapeSession.cancelConfirmation()
                    errorMessage = nil
                },
                onExtendRest: { minutes in
                    perform { try session.extendRest(minutes: minutes) }
                },
                onFocusNow: {
                    perform { try session.focusNow() }
                }
            )

            HStack(spacing: 8) {
                Button("Reload fixture") { load(session.entry) }
                    .accessibilityIdentifier("temporal-lab.a12-reload")
                Button("Close A12 run", action: closeRun)
                    .accessibilityIdentifier("temporal-lab.a12-close")
                Spacer()
                Text("Actual intervals: \(session.actualIntervalCount) · planned blocks unchanged: \(session.plannedBlockCount)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("temporal-lab.a12-plan-count")
            }

            Text("Temporary repository: \(session.storePath)")
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
        }
    }

    private func currentSummary(
        _ session: M3RestPresentationLabSession
    ) -> String {
        guard let current = session.currentActual else {
            return "None · no active Actual"
        }
        let binding = current.plannedOccurrenceID == nil
            ? "temporary"
            : "scheduled · \(session.title(for: current))"
        return "\(current.kind.rawValue.capitalized) · \(binding) · execution …\(current.executionID.uuidString.suffix(6))"
    }

    private func extensionSummary(
        _ session: M3RestPresentationLabSession
    ) -> String {
        guard let progress = session.extensionProgress else {
            return session.isRestActive ? "0 / 15 min · none added" : "Not applicable"
        }
        return "\(progress.totalSeconds / 60) / 15 min · ends \(M3RestPresentationLabFormatting.timestamp(progress.effectiveEndAt))"
    }

    private func send(
        _ action: AppAction,
        to session: M3RestPresentationLabSession
    ) {
        switch action {
        case .startFocus:
            perform { try session.focusNow() }
        case let .extendRest(by: seconds):
            guard seconds == 60 || seconds == 5 * 60 else {
                errorMessage = "The A12 caller only accepts the production +1/+5 controls."
                return
            }
            perform { try session.extendRest(minutes: Int(seconds / 60)) }
        default:
            errorMessage = "Unsupported action from the accepted Rest view: \(action)."
        }
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            errorMessage = nil
        } catch {
            errorMessage = "A12 action failed: \(error)"
        }
    }

    private func load(_ entry: M3RestPresentationLabEntry) {
        closeRun()
        errorMessage = nil
        do {
            let opened = try M3RestPresentationLabSession.open(entry)
            session = opened
            escapeSession.update(isControlDisplay: true)
        } catch {
            session = nil
            errorMessage = "A12 fixture could not be opened. Production and shared Lab data are unchanged. \(error)"
        }
    }

    private func refreshVisibleCountdown() async {
        guard shouldRefreshLivePresentation else { return }
        refreshSessionFromTimestamp()

        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            guard !Task.isCancelled, shouldRefreshLivePresentation else { return }
            refreshSessionFromTimestamp()
        }
    }

    private func refreshSessionFromTimestamp() {
        guard let session else { return }
        do {
            try session.refreshFromTimestamp(at: Date())
        } catch {
            errorMessage = "A12 clock refresh failed: \(error)"
        }
    }

    private func closeRun() {
        session?.close()
        session = nil
        escapeSession.cancelConfirmation()
        escapeSession.update(isControlDisplay: false)
        errorMessage = nil
    }
}

@MainActor
struct M3RestPresentationLabLivePreview: View {
    let session: M3RestPresentationLabSession
    let escapeSession: BreakPresentationEscapeSession
    let isFixtureVisible: Bool
    let onAction: (AppAction) -> Void
    let onSwitchToOnScreen: () -> Void
    let onShowBreakScreen: () -> Void
    let onExtendRest: (Int) -> Void
    let onFocusNow: () -> Void

    @FocusState private var breakPresentationHasFocus: Bool
    @State private var breakPresentationControlHasFocus = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                GridRow {
                    Text("Lab time").foregroundStyle(.secondary)
                    Text(M3RestPresentationLabFormatting.timestamp(session.now))
                        .monospacedDigit()
                        .accessibilityIdentifier("temporal-lab.a12-time")
                }
                GridRow {
                    Text("Presentation").foregroundStyle(.secondary)
                    Text(session.presentationStatusTitle)
                        .accessibilityIdentifier("temporal-lab.a12-mode")
                }
                GridRow {
                    Text("Next boundary").foregroundStyle(.secondary)
                    Text(session.nextBoundaryAt
                        .map(M3RestPresentationLabFormatting.timestamp) ?? "None")
                        .monospacedDigit()
                        .accessibilityIdentifier("temporal-lab.a12-next-boundary")
                }
            }
            .font(.callout)

            if let state = session.breakViewState {
                presentationSurface(state)
            } else {
                completedSurface
            }
        }
        .onAppear(perform: updateBreakPresentationFocus)
        .onChange(of: isFixtureVisible) { _, _ in
            updateBreakPresentationFocus()
        }
        .onChange(of: session.mode) { _, _ in
            updateBreakPresentationFocus()
        }
        .onChange(of: session.currentExecutionID) { _, _ in
            updateBreakPresentationFocus()
        }
        .onChange(of: session.isRestActive) { _, _ in
            updateBreakPresentationFocus()
        }
        .onChange(of: escapeSession.showsConfirmationCard) { _, isPresented in
            if !isPresented {
                updateBreakPresentationFocus()
            }
        }
    }

    private func updateBreakPresentationFocus() {
        let shouldFocusBreakPresentation = isFixtureVisible
            && session.isRestActive
            && session.mode == .offScreen
        breakPresentationHasFocus = shouldFocusBreakPresentation
        if !shouldFocusBreakPresentation {
            breakPresentationControlHasFocus = false
        }
    }

    @ViewBuilder
    private func presentationSurface(
        _ state: BreakPresentationViewState
    ) -> some View {
        if session.mode == .offScreen {
            breakScreen(state)
        } else {
            onScreenRest(state)
        }
    }

    @ViewBuilder
    private func breakScreen(
        _ state: BreakPresentationViewState
    ) -> some View {
        let content = BreakPresentationView(
            state: state,
            showsPrimaryControls: true,
            send: onAction,
            dismissPresentation: onSwitchToOnScreen,
            escapeSession: escapeSession,
            controlFocusChanged: { isFocused in
                breakPresentationControlHasFocus = isFocused
            },
            usesConfirmationCancelShortcut: false
        )
        .frame(height: 320)
        .focusable()
        .focused($breakPresentationHasFocus)
        .accessibilityIdentifier("temporal-lab.a12.break-screen")

        let shouldRouteEscape = M3RestPresentationLabEscapeRoute.isActive(
            fixtureVisible: isFixtureVisible,
            previewFocused: breakPresentationHasFocus,
            previewControlFocused: breakPresentationControlHasFocus,
            restActive: session.isRestActive,
            mode: session.mode
        )
        content.onExitCommand(
            perform: shouldRouteEscape ? {
                if escapeSession.showsConfirmationCard {
                    escapeSession.cancelConfirmation()
                } else {
                    escapeSession.handleEscape()
                }
            } : nil
        )
    }

    private func onScreenRest(
        _ state: BreakPresentationViewState
    ) -> some View {
        ZStack {
            DaylightCurrentSceneView(
                snapshot: state.ambientSnapshot,
                animated: true
            )
            VStack(spacing: 12) {
                Text("On-screen Rest")
                    .font(.title2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("temporal-lab.a12.on-screen-title")

                Text(BreakPresentationPresentation.remainingTime(
                    seconds: state.remainingSeconds
                ))
                .font(.system(size: 58, weight: .ultraLight, design: .rounded))
                .monospacedDigit()
                .accessibilityLabel("Rest remaining")
                .accessibilityIdentifier("temporal-lab.a12.on-screen-countdown")

                Text("The Break Screen is hidden. This Rest continues.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        onScreenButtons
                    }
                    VStack(spacing: 8) {
                        onScreenButtons
                    }
                }
            }
            .padding(20)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 320)
        .accessibilityIdentifier("temporal-lab.a12.on-screen-rest")
    }

    @ViewBuilder
    private var onScreenButtons: some View {
        Button("Show Break Screen", action: onShowBreakScreen)
            .accessibilityIdentifier("temporal-lab.a12-show-break-screen")

        if session.availableExtensionMinutes.contains(1) {
            Button("+1 minute") { onExtendRest(1) }
                .accessibilityIdentifier("temporal-lab.a12-extend-one")
        }
        if session.availableExtensionMinutes.contains(5) {
            Button("+5 minutes") { onExtendRest(5) }
                .accessibilityIdentifier("temporal-lab.a12-extend-five")
        }

        Button("Focus Now", action: onFocusNow)
            .buttonStyle(DaylightPrimaryButtonStyle())
            .accessibilityIdentifier("temporal-lab.a12-focus-now")

        if session.availableExtensionMinutes.isEmpty {
            Text("No legal extension remains under the 15-minute cap or tracking end.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("temporal-lab.a12-no-extension")
        }
    }

    @ViewBuilder
    private var completedSurface: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let current = session.currentActual {
                switch current.kind {
                case .focus:
                    Text(
                        current.plannedOccurrenceID == nil
                            ? "A temporary Focus is active."
                            : "A scheduled Focus is active."
                    )
                    .font(.headline)
                    .accessibilityIdentifier("temporal-lab.a12-focus-active")
                case .idle:
                    Text("Idle is active. No Rest is currently presented.")
                        .font(.headline)
                        .accessibilityIdentifier("temporal-lab.a12-idle-active")
                default:
                    Text("\(current.kind.rawValue.capitalized) is active. No Rest is currently presented.")
                        .font(.headline)
                        .accessibilityIdentifier("temporal-lab.a12-other-active")
                }
                Text("Current execution …\(current.executionID.uuidString.suffix(6))")
                    .font(.caption.monospaced())
            } else {
                Text("No tracked execution is active.")
                    .font(.headline)
                    .accessibilityIdentifier("temporal-lab.a12-no-active-rest")
            }
        }
        .frame(maxWidth: .infinity, minHeight: 150, alignment: .leading)
    }
}

enum M3RestPresentationLabFormatting {
    static func timestamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = M3ManualActionLabScenario.timeZone
        let value = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: date
        )
        return String(
            format: "%04d-%02d-%02d %02d:%02d:%02d UTC",
            value.year ?? 0,
            value.month ?? 0,
            value.day ?? 0,
            value.hour ?? 0,
            value.minute ?? 0,
            value.second ?? 0
        )
    }
}
#endif
