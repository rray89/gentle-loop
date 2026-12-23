import SwiftUI

import GentleLoopCore
import GentleLoopDesign

/// The setup window. It edits the store's draft as read in one Reset
/// generation. A committed Reset replaces that draft, so the window then
/// starts again from the fresh one instead of keeping, and later
/// resubmitting, the choices made before the Reset.
public struct OnboardingView: View {
    private let store: GentleLoopAppStore
    private let dismissOnCompletion: Bool
    private let onFinish: (@MainActor () -> Void)?
    #if DEBUG
    private var draftAppearedForTesting:
        (@MainActor (OnboardingProgress) -> Void)?
    #endif

    /// - Parameter onFinish: Runs once Finish Setup has been saved, just
    ///   before this view dismisses its window. The normal onboarding scene
    ///   uses it to hand off to the main window; hosts that pass nothing
    ///   keep dismissal only.
    public init(
        store: GentleLoopAppStore,
        onFinish: (@MainActor () -> Void)? = nil
    ) {
        self.init(store: store, dismissOnCompletion: true, onFinish: onFinish)
    }

    init(
        store: GentleLoopAppStore,
        dismissOnCompletion: Bool,
        onFinish: (@MainActor () -> Void)? = nil
    ) {
        self.store = store
        self.dismissOnCompletion = dismissOnCompletion
        self.onFinish = onFinish
    }

    #if DEBUG
    /// Debug-only: reports the draft each setup page starts from when it
    /// appears, so tests can see the window start again after a Reset.
    init(
        store: GentleLoopAppStore,
        draftAppearedForTesting:
            @escaping @MainActor (OnboardingProgress) -> Void
    ) {
        self.init(store: store)
        self.draftAppearedForTesting = draftAppearedForTesting
    }
    #endif

    public var body: some View {
        draftView
            .id(Self.draftIdentity(of: store))
    }

    private var draftView: OnboardingDraftView {
        let view = OnboardingDraftView(
            store: store,
            draftGeneration: Self.draftIdentity(of: store),
            dismissOnCompletion: dismissOnCompletion,
            onFinish: onFinish
        )
        #if DEBUG
        var testedView = view
        testedView.draftAppearedForTesting = draftAppearedForTesting
        return testedView
        #else
        return view
        #endif
    }

    /// The identity of the open draft. It changes only when a Reset
    /// commits, which discards the draft view's state and reads the
    /// store's fresh draft again.
    static func draftIdentity(of store: GentleLoopAppStore) -> UInt {
        store.resetGeneration
    }
}

extension OnboardingView {
    enum FinishSetupOutcome: Equatable {
        /// Setup is complete: the handoff ran, then setup dismissed.
        case finished
        /// The store now honours only Quit, so setup closed without
        /// opening another window.
        case closed
        /// Setup was not complete once the save returned. Finish Setup runs
        /// as one store operation, so a Reset cannot land in between; this
        /// keeps the handoff from ever opening the main window early.
        case reopened(OnboardingProgress)
        /// A Reset committed before the save could run, so nothing was
        /// saved. Setup stays on screen, rebuilt from the fresh draft.
        case supersededByReset
        case failed(feedbackKey: String)
    }

    /// Saves Finish Setup, then hands off and dismisses only while setup is
    /// complete and the store still takes ordinary actions. If a Reset
    /// superseded it, setup stays on screen and shows the fresh draft
    /// instead of the old one.
    /// - Parameter draftGeneration: The Reset generation `progress` was
    ///   read in. Without one, it is the store's current generation.
    static func finishSetup(
        _ progress: OnboardingProgress,
        readIn draftGeneration: UInt? = nil,
        store: GentleLoopAppStore,
        onFinish: (@MainActor () -> Void)?,
        dismiss: @MainActor () -> Void
    ) async -> FinishSetupOutcome {
        do {
            try await store.completeOnboarding(
                progress,
                readIn: draftGeneration ?? store.resetGeneration
            )
        } catch GentleLoopConfigurationApplicationError.supersededByReset {
            return .supersededByReset
        } catch {
            return .failed(feedbackKey: "onboarding.error.finish")
        }
        // A quit, drain, Clear History or Reset recovery began during the
        // save. Setup cannot go on and no window may open, so close setup
        // as Finish Setup did before the handoff existed.
        if store.refusesOrdinaryActions {
            dismiss()
            return .closed
        }
        guard store.onboardingProgress.isCompleted else {
            return .reopened(store.onboardingProgress)
        }
        onFinish?()
        dismiss()
        return .finished
    }
}

struct OnboardingDraftView: View {
    private let store: GentleLoopAppStore
    /// The Reset generation this draft was read in. Every save and
    /// preview carries it, so a task this page started before a Reset
    /// cannot save its old draft over the fresh one or start a preview on
    /// it.
    private let draftGeneration: UInt
    /// False only for the isolated setup host, which keeps its window.
    private let dismissOnCompletion: Bool
    private let onFinish: (@MainActor () -> Void)?

    @State private var progress: OnboardingProgress
    /// The Ready line's answer and the query it answers; shown only while
    /// that query is still the current one.
    @State private var firstFocusAnswer: ReadyFirstFocusAnswer?
    @State private var isWorking = false
    @State private var feedbackKey: String?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    #if DEBUG
    var draftAppearedForTesting:
        (@MainActor (OnboardingProgress) -> Void)?
    #endif

    init(
        store: GentleLoopAppStore,
        draftGeneration: UInt,
        dismissOnCompletion: Bool = true,
        onFinish: (@MainActor () -> Void)?
    ) {
        self.store = store
        self.draftGeneration = draftGeneration
        self.dismissOnCompletion = dismissOnCompletion
        self.onFinish = onFinish
        _progress = State(initialValue: store.onboardingProgress)
    }

    var body: some View {
        ZStack {
            DaylightCurrentSceneView(
                snapshot: store.ambient(at: store.currentDate()),
                animated: true
            )
            .opacity(colorScheme == .dark ? 0.40 : 0.54)

            HStack(spacing: 0) {
                stepRail
                Divider()
                content
            }
            .background(.regularMaterial)
            .clipShape(
                RoundedRectangle(
                    cornerRadius: 26,
                    style: .continuous
                )
            )
            .overlay {
                RoundedRectangle(
                    cornerRadius: 26,
                    style: .continuous
                )
                .stroke(.separator.opacity(0.45), lineWidth: 0.5)
            }
            .padding(28)
        }
        .frame(minWidth: 900, minHeight: 650)
        .background(DaylightColor.surface(colorScheme: colorScheme))
        .accessibilityIdentifier(AccessibilityID.onboardingRoot)
        #if DEBUG
        .onAppear { draftAppearedForTesting?(progress) }
        #endif
    }

    private var stepRail: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 12) {
                // The selected app-icon shape, as in the main window.
                GentleLoopBrandMarkView(style: store.iconPreference.style)
                    .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.string("app.name"))
                        .font(.headline)
                    Text(L10n.string("onboarding.setup"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 13) {
                ForEach(OnboardingStep.allCases, id: \.self) { step in
                    HStack(spacing: 10) {
                        Image(systemName: stepSymbol(step))
                            .frame(width: 18)
                            .foregroundStyle(
                                step == progress.currentStep
                                    ? .primary
                                    : .secondary
                            )
                        Text(L10n.string(stepTitleKey(step)))
                            .font(
                                step == progress.currentStep
                                    ? .callout.weight(.semibold)
                                    : .callout
                            )
                            .foregroundStyle(
                                step == progress.currentStep
                                    ? .primary
                                    : .secondary
                            )
                    }
                    .accessibilityAddTraits(
                        step == progress.currentStep
                            ? .isSelected
                            : []
                    )
                }
            }

            Spacer()

            Text(L10n.string("onboarding.local_first"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(26)
        .frame(width: 220, alignment: .leading)
    }

    private var content: some View {
        VStack(spacing: 0) {
            ScrollView {
                Group {
                    switch progress.currentStep {
                    case .value:
                        valueStep
                    case .workday:
                        workdayStep
                    case .cadence:
                        cadenceStep
                    case .style:
                        styleStep
                    case .presentation:
                        presentationStep
                    case .launchAtLogin:
                        launchAtLoginStep
                    case .ready:
                        readyStep
                    }
                }
                .padding(34)
                .frame(maxWidth: 680, alignment: .leading)
            }

            Divider()
            navigationBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var valueStep: some View {
        onboardingSection(
            eyebrow: "onboarding.value.eyebrow",
            title: "onboarding.value.title",
            detail: "onboarding.value.detail"
        ) {
            VStack(alignment: .leading, spacing: 15) {
                valueRow(
                    symbol: "timer",
                    title: "onboarding.value.rhythm.title",
                    detail: "onboarding.value.rhythm.detail"
                )
                valueRow(
                    symbol: "sun.horizon",
                    title: "onboarding.value.scene.title",
                    detail: "onboarding.value.scene.detail"
                )
                valueRow(
                    symbol: "macbook",
                    title: "onboarding.value.mac.title",
                    detail: "onboarding.value.mac.detail"
                )
            }
        }
    }

    private var workdayStep: some View {
        onboardingSection(
            eyebrow: "onboarding.workday.eyebrow",
            title: "onboarding.workday.title",
            detail: "onboarding.workday.detail"
        ) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                ForEach(workdaysMondayFirst) { $workday in
                    GridRow {
                        let dayName = weekdayName(workday.weekday)
                        Text(verbatim: dayName)
                            .onTapGesture { workday.enabled.toggle() }
                            .accessibilityHidden(true)

                        Toggle(dayName, isOn: $workday.enabled)
                            .labelsHidden()
                            .toggleStyle(.switch)

                        Spacer()

                        WorkdayTimeField(
                            title: L10n.string("onboarding.workday.start"),
                            minute: $workday.startMinute,
                            enabled: workday.enabled
                        )

                        Text("–").foregroundStyle(.secondary)

                        WorkdayTimeField(
                            title: L10n.string("onboarding.workday.end"),
                            minute: $workday.endMinute,
                            enabled: workday.enabled
                        )
                    }
                    if workday.weekday != .sunday {
                        Divider().gridCellUnsizedAxes(.horizontal)
                    }
                }
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 16)
            .background(
                .thinMaterial,
                in: RoundedRectangle(cornerRadius: 16)
            )
        }
    }

    private var workdaysMondayFirst: [Binding<OnboardingWorkday>] {
        let days: [Weekday] = [.monday, .tuesday, .wednesday, .thursday, .friday, .saturday, .sunday]
        return days.compactMap { day in
            $progress.workdays.first { $0.wrappedValue.weekday == day }
        }
    }

    private var cadenceStep: some View {
        onboardingSection(
            eyebrow: "onboarding.cadence.eyebrow",
            title: "onboarding.cadence.title",
            detail: "onboarding.cadence.detail"
        ) {
            VStack(alignment: .leading, spacing: 18) {
                Picker(
                    L10n.string("onboarding.cadence.starting_point"),
                    selection: cadencePreset
                ) {
                    Text(L10n.string("onboarding.cadence.recommended"))
                        .tag(true)
                    Text(L10n.string("onboarding.cadence.custom"))
                        .tag(false)
                }
                .pickerStyle(.segmented)

                cadenceRow(
                    title: "settings.focus",
                    value: cadenceMinutes(\.focusDuration),
                    range: 5...180,
                    step: 5
                )
                cadenceRow(
                    title: "settings.short_rest",
                    value: cadenceMinutes(\.shortRestDuration),
                    range: 5...60,
                    step: 5
                )
                cadenceRow(
                    title: "settings.long_rest",
                    value: cadenceMinutes(\.longRestDuration),
                    range: 10...120,
                    step: 5
                )

                LabeledContent(
                    L10n.string("settings.long_rest_after")
                ) {
                    Stepper(
                        L10n.focusIntervals(
                            progress.cadence.longRestAfterFocusCount
                        ),
                        value: cadenceCount,
                        in: 1...8
                    )
                }
            }
            .padding(18)
            .background(
                .thinMaterial,
                in: RoundedRectangle(cornerRadius: 16)
            )

            Label(
                L10n.string("onboarding.cadence.not_medical"),
                systemImage: "pencil.and.list.clipboard"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var styleStep: some View {
        onboardingSection(
            eyebrow: "onboarding.style.eyebrow",
            title: "onboarding.style.title",
            detail: "onboarding.style.detail"
        ) {
            HStack(alignment: .top, spacing: 14) {
                styleCard(
                    style: .gentle,
                    symbol: "hand.raised",
                    title: "onboarding.style.gentle",
                    detail: "onboarding.style.gentle.detail"
                )
                styleCard(
                    style: .immersive,
                    symbol: "rectangle.inset.filled",
                    title: "onboarding.style.immersive",
                    detail: "onboarding.style.immersive.detail"
                )
            }

            VStack(alignment: .leading, spacing: 10) {
                Label(
                    L10n.string("onboarding.style.escape"),
                    systemImage: "escape"
                )
                Label(
                    L10n.string("onboarding.style.unknown"),
                    systemImage: "shield.lefthalf.filled"
                )
            }
            .font(.callout)
            .padding(16)
            .background(
                .thinMaterial,
                in: RoundedRectangle(cornerRadius: 16)
            )
        }
    }

    private var presentationStep: some View {
        onboardingSection(
            eyebrow: "onboarding.presentation.eyebrow",
            title: "onboarding.presentation.title",
            detail: "onboarding.presentation.detail"
        ) {
            DaylightCurrentSceneView(
                snapshot: store.ambient(at: store.currentDate()),
                animated: true
            )
            .frame(height: 205)
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(alignment: .bottomLeading) {
                Text(L10n.string("onboarding.presentation.preview"))
                    .font(.caption.weight(.semibold))
                    .padding(10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(12)
            }

            VStack(alignment: .leading, spacing: 14) {
                Toggle(
                    L10n.string("onboarding.presentation.sound"),
                    isOn: $progress.breakExperience.soundEnabled
                )

                Picker(
                    L10n.string("onboarding.presentation.displays"),
                    selection:
                        $progress.breakExperience.displaySelection
                ) {
                    Text(L10n.string(
                        "onboarding.presentation.all_displays"
                    ))
                    .tag(BreakDisplaySelection.allDisplays)
                    Text(L10n.string(
                        "onboarding.presentation.main_display"
                    ))
                    .tag(BreakDisplaySelection.mainDisplay)
                }

                Text(L10n.string(
                    "onboarding.presentation.accessibility"
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                Button(L10n.string("control.preview")) {
                    previewBreak()
                }
                .buttonStyle(.bordered)
                .disabled(isWorking)
            }
            .padding(16)
            .background(
                .thinMaterial,
                in: RoundedRectangle(cornerRadius: 16)
            )
        }
    }

    private var launchAtLoginStep: some View {
        onboardingSection(
            eyebrow: "onboarding.login.eyebrow",
            title: "onboarding.login.title",
            detail: "onboarding.login.detail"
        ) {
            Toggle(
                isOn: $progress.launchAtLoginEnabled
            ) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.string("onboarding.login.toggle"))
                        .font(.headline)
                    Text(L10n.string("onboarding.login.toggle.detail"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .padding(18)
            .background(
                .thinMaterial,
                in: RoundedRectangle(cornerRadius: 16)
            )

            Label(
                L10n.string("onboarding.login.choice"),
                systemImage: "checkmark.shield"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var readyStep: some View {
        onboardingSection(
            eyebrow: "onboarding.ready.eyebrow",
            title: "onboarding.ready.active.title",
            detail: "onboarding.ready.active.detail"
        ) {
            DaylightCurrentSceneView(
                snapshot: store.ambient(at: store.currentDate()),
                animated: true
            )
            .frame(height: 220)
            .clipShape(RoundedRectangle(cornerRadius: 18))

            if let transition = store.status().nextTransition {
                Label(
                    transitionLabel(transition),
                    systemImage: "clock"
                )
                .font(.headline)
            } else if
                let answer = firstFocusAnswer,
                answer.query == readyFirstFocusQuery,
                let firstFocus = answer.firstFocus
            {
                Label(
                    firstFocus.readyLine(
                        focusMinutes: Int(progress.cadence.focusDuration / 60)
                    ),
                    systemImage: "clock"
                )
                .font(.headline)
            }

            Label(
                L10n.string("onboarding.ready.status"),
                systemImage: "menubar.rectangle"
            )
            .foregroundStyle(.secondary)
        }
        .task(id: readyFirstFocusQuery) {
            await refreshFirstFocus()
        }
    }

    private var navigationBar: some View {
        HStack(spacing: 12) {
            if let feedbackKey {
                Label(
                    L10n.string(feedbackKey),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.red)
            }

            Spacer()

            if progress.currentStep.previous != nil {
                Button(L10n.string("onboarding.back")) {
                    moveBack()
                }
                .disabled(isWorking)
            }

            switch progress.currentStep {
            case .value, .workday, .cadence, .style,
                    .presentation, .launchAtLogin:
                Button(L10n.string("onboarding.continue")) {
                    moveForward()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isWorking)
                .accessibilityIdentifier(
                    AccessibilityID.onboardingContinue
                )
            case .ready:
                Button(L10n.string("onboarding.finish")) {
                    finish()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isWorking)
                .accessibilityIdentifier(
                    AccessibilityID.onboardingFinish
                )
            }
        }
        .padding(.horizontal, 26)
        .frame(height: 66)
    }

    private func onboardingSection<Content: View>(
        eyebrow: String,
        title: String,
        detail: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 7) {
                Text(L10n.string(eyebrow).uppercased())
                    .font(.caption.weight(.semibold))
                    .tracking(1.3)
                    .foregroundStyle(.secondary)
                Text(L10n.string(title))
                    .font(.largeTitle.weight(.light))
                Text(L10n.string(detail))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            content()
        }
    }

    private func valueRow(
        symbol: String,
        title: String,
        detail: String
    ) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.title3)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.string(title)).font(.headline)
                Text(L10n.string(detail))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func styleCard(
        style: BreakEnforcementStyle,
        symbol: String,
        title: String,
        detail: String
    ) -> some View {
        let isSelected =
            progress.breakExperience.enforcementStyle == style
        return Button {
            progress.breakExperience.enforcementStyle = style
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: symbol).font(.title2)
                Text(L10n.string(title)).font(.headline)
                Text(L10n.string(detail))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(
                    systemName:
                        isSelected ? "checkmark.circle.fill" : "circle"
                )
            }
            .frame(maxWidth: .infinity, minHeight: 170, alignment: .leading)
            .padding(16)
            .background(
                isSelected
                    ? Color.accentColor.opacity(0.12)
                    : Color.primary.opacity(0.035),
                in: RoundedRectangle(cornerRadius: 16)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 16)
                    .stroke(
                        isSelected
                            ? Color.accentColor.opacity(0.65)
                            : Color.secondary.opacity(0.2)
                    )
            }
        }
        .buttonStyle(.plain)
    }

    private func cadenceRow(
        title: String,
        value: Binding<Int>,
        range: ClosedRange<Int>,
        step: Int
    ) -> some View {
        LabeledContent(L10n.string(title)) {
            Stepper(
                L10n.abbreviatedMinutes(value.wrappedValue),
                value: value,
                in: range,
                step: step
            )
            .monospacedDigit()
        }
    }

    private func moveForward() {
        persist { $0.moveForward() }
    }

    private func moveBack() {
        persist { $0.moveBack() }
    }

    private func persist(
        mutation: @escaping (inout OnboardingProgress) -> Void
    ) {
        isWorking = true
        feedbackKey = nil
        var next = progress
        mutation(&next)
        Task { @MainActor in
            do {
                try await store.saveOnboardingProgress(
                    next,
                    readIn: draftGeneration
                )
                progress = next
            } catch {
                feedbackKey = "onboarding.error.save"
            }
            isWorking = false
        }
    }

    private func finish() {
        isWorking = true
        feedbackKey = nil
        Task { @MainActor in
            // After .supersededByReset there is nothing to do: the Reset
            // changed the draft identity, so this view's state is already
            // being replaced by the fresh draft.
            switch await OnboardingView.finishSetup(
                progress,
                readIn: draftGeneration,
                store: store,
                onFinish: onFinish,
                dismiss: { if dismissOnCompletion { dismiss() } }
            ) {
            case .finished, .closed, .supersededByReset:
                break
            case let .reopened(current):
                progress = current
            case let .failed(key):
                feedbackKey = key
            }
            isWorking = false
        }
    }

    private func previewBreak() {
        guard !isWorking else { return }
        isWorking = true
        feedbackKey = nil
        Task { @MainActor in
            do {
                try await store.saveOnboardingProgress(
                    progress,
                    readIn: draftGeneration
                )
                _ = await store.send(
                    .startBreakPreview,
                    readIn: draftGeneration
                )
            } catch {
                feedbackKey = "onboarding.error.save"
            }
            isWorking = false
        }
    }

    private var readyFirstFocusQuery: ReadyFirstFocusQuery {
        ReadyFirstFocusQuery(
            progress: progress,
            configuration: store.configuration,
            automation: store.sessionState.automation
        )
    }

    /// Asks the store when Finish Setup begins the first focus. The store
    /// reads saved plans for that, so it answers off the main actor. Asked
    /// again when the draft changes and at each minute, so a Ready step
    /// left open across a workday start or end still says what Finish
    /// Setup does.
    private func refreshFirstFocus() async {
        while !Task.isCancelled {
            let query = readyFirstFocusQuery
            let value = await store.onboardingFirstFocus(for: progress)
            guard !Task.isCancelled else { return }
            firstFocusAnswer = ReadyFirstFocusAnswer(
                query: query,
                firstFocus: value
            )
            let now = Date().timeIntervalSinceReferenceDate
            let nextMinute = (now / 60).rounded(.down) * 60 + 60
            try? await Task.sleep(for: .seconds(nextMinute - now))
        }
    }

    private func transitionLabel(
        _ transition: StatusTransition
    ) -> String {
        let time = transition.at.formatted(
            date: .omitted,
            time: .shortened
        )
        let key = switch transition.destination {
        case .rest: "transition.rest_at"
        case .focus: "transition.focus_at"
        case .end: "transition.ends_at"
        }
        return L10n.format(key, arguments: [time])
    }

    private var cadencePreset: Binding<Bool> {
        Binding(
            get: {
                progress.cadence == .recommended
            },
            set: { isRecommended in
                if isRecommended {
                    progress.cadence = .recommended
                }
            }
        )
    }

    private func cadenceMinutes(
        _ keyPath: KeyPath<RoutineCadence, TimeInterval>
    ) -> Binding<Int> {
        Binding(
            get: {
                Int(progress.cadence[keyPath: keyPath] / 60)
            },
            set: { value in
                replaceCadence(
                    keyPath: keyPath,
                    duration: TimeInterval(value * 60)
                )
            }
        )
    }

    private var cadenceCount: Binding<Int> {
        Binding(
            get: { progress.cadence.longRestAfterFocusCount },
            set: { value in
                progress.cadence = RoutineCadence(
                    focusDuration: progress.cadence.focusDuration,
                    shortRestDuration:
                        progress.cadence.shortRestDuration,
                    longRestDuration:
                        progress.cadence.longRestDuration,
                    longRestAfterFocusCount: value,
                    headsUpDuration: progress.cadence.headsUpDuration
                )
            }
        )
    }

    private func replaceCadence(
        keyPath: KeyPath<RoutineCadence, TimeInterval>,
        duration: TimeInterval
    ) {
        let cadence = progress.cadence
        progress.cadence = RoutineCadence(
            focusDuration:
                keyPath == \RoutineCadence.focusDuration
                    ? duration
                    : cadence.focusDuration,
            shortRestDuration:
                keyPath == \RoutineCadence.shortRestDuration
                    ? duration
                    : cadence.shortRestDuration,
            longRestDuration:
                keyPath == \RoutineCadence.longRestDuration
                    ? duration
                    : cadence.longRestDuration,
            longRestAfterFocusCount:
                cadence.longRestAfterFocusCount,
            headsUpDuration: cadence.headsUpDuration
        )
    }

    private func weekdayName(_ weekday: Weekday) -> String {
        Calendar.autoupdatingCurrent.weekdaySymbols[
            weekday.rawValue - 1
        ]
    }

    private func stepTitleKey(_ step: OnboardingStep) -> String {
        "onboarding.step.\(step.rawValue)"
    }

    private func stepSymbol(_ step: OnboardingStep) -> String {
        switch step {
        case .value:
            "sparkles"
        case .workday:
            "calendar"
        case .cadence:
            "timer"
        case .style:
            "hand.raised"
        case .presentation:
            "sun.horizon"
        case .launchAtLogin:
            "power"
        case .ready:
            "flag.checkered"
        }
    }
}

/// What the Ready line depends on besides time: a change asks again at
/// once, and an answer to an earlier query is not shown.
private struct ReadyFirstFocusQuery: Equatable {
    let progress: OnboardingProgress
    let configuration: GentleLoopConfiguration
    let automation: AutomationState
}

private struct ReadyFirstFocusAnswer {
    let query: ReadyFirstFocusQuery
    let firstFocus: OnboardingFirstFocus?
}
