import Observation
import SwiftUI
import UniformTypeIdentifiers

import GentleLoopCore
import GentleLoopDesign

/// Stable identity for the fixed settings sidebar destinations.
private enum GentleLoopSettingsDestination:
    Hashable, Sendable, Identifiable
{
    case general
    case schedule
    case appearance
    case protection
    case support
    case dataAndHistory

    var id: Self { self }

    /// Localization key for the sidebar row and the fixed page header.
    var titleKey: String {
        switch self {
        case .general:
            "settings.general"
        case .schedule:
            "schedule.title"
        case .appearance:
            "settings.appearance"
        case .protection:
            "settings.protection"
        case .support:
            "settings.support"
        case .dataAndHistory:
            "settings.data_history"
        }
    }

    /// Sidebar row symbol.
    var systemImage: String {
        switch self {
        case .general:
            "slider.horizontal.3"
        case .schedule:
            "calendar"
        case .appearance:
            "circle.lefthalf.filled"
        case .protection:
            "shield.lefthalf.filled"
        case .support:
            "lifepreserver"
        case .dataAndHistory:
            "externaldrive"
        }
    }
}

/// Window metrics shared by the Settings scene and its root view.
public enum GentleLoopSettingsWindowMetrics {
    public static let minimumContentSize = CGSize(
        width: 760,
        height: 520
    )

    public static let defaultContentSize = CGSize(
        width: 900,
        height: 620
    )
}

private enum GentleLoopSettingsLayout {
    static let destinations:
        [GentleLoopSettingsDestination] = [
            .general,
            .schedule,
            .appearance,
            .protection,
            .support,
            .dataAndHistory,
        ]

    static let defaultDestination:
        GentleLoopSettingsDestination = .general

    static let sidebarWidth: CGFloat = 220
    static let persistenceDebounceMilliseconds: Int64 = 350
}

private struct GentleLoopSettingsScrollMetrics: Equatable {
    var offsetY: CGFloat = 0
    var contentHeight: CGFloat = 0
    var containerHeight: CGFloat = 0
}

enum GentleLoopSettingsScrollPaging {
    enum Direction {
        case up
        case down
    }

    static func targetY(
        currentY: CGFloat,
        contentHeight: CGFloat,
        containerHeight: CGFloat,
        direction: Direction
    ) -> CGFloat {
        let maximumY = max(contentHeight - containerHeight, 0)
        let pageDistance = max(containerHeight * 0.9, 1)
        let proposedY = switch direction {
        case .up:
            currentY - pageDistance
        case .down:
            currentY + pageDistance
        }
        return min(max(proposedY, 0), maximumY)
    }
}

enum GentleLoopSettingsAutosavePresentation {
    static func headerMessage(
        destination: String,
        failureTitle: String
    ) -> String {
        "\(failureTitle) · \(destination)"
    }
}

@MainActor
@Observable
final class GentleLoopSettingsAutosaveCoordinator {
    private final class WeakReference {
        weak var value: GentleLoopSettingsAutosaveCoordinator?

        init(_ value: GentleLoopSettingsAutosaveCoordinator) {
            self.value = value
        }
    }

    private static var activeCoordinators: [WeakReference] = []

    #if DEBUG
    enum InjectedFailure: Sendable {
        case validation
        case storage
    }
    #endif

    enum Domain: Hashable, Sendable {
        case cadence
        case workdays
        case breakExperience
        case appearance
        case interruptionProtection
        case protectedApplications
        case executionPolicy
    }

    enum Status: Equatable {
        case idle
        case saving
        case saved
        case error(String)
    }

    private struct Request {
        let draft: GentleLoopConfigurationDraft
        let domains: Set<Domain>
        let workdayIDs: Set<UUID>
        let feedbackGeneration: UInt

        func acknowledgingWorkdays(
            _ written: [WorkdayConfigurationDraft],
            keeping futureWriteIDs: Set<UUID> = []
        ) -> Self {
            let remaining = workdayIDs.filter { id in
                if futureWriteIDs.contains(id) { return true }
                guard let intended = draft.workdays.first(where: { $0.id == id }),
                      let saved = written.first(where: { $0.id == id }) else { return true }
                return intended.enabled != saved.enabled
                    || intended.startMinute != saved.startMinute
                    || intended.endMinute != saved.endMinute
            }
            return Self(draft: draft, domains: domains, workdayIDs: remaining,
                        feedbackGeneration: feedbackGeneration)
        }
    }

    private(set) var status: Status = .idle
    private(set) var failedDomains: Set<Domain> = []
    private(set) var workdayConflicts: [WorkdayPlanConflict] = []

    @ObservationIgnored
    private let debounceDuration: Duration
    @ObservationIgnored
    private let currentConfiguration: () -> GentleLoopConfiguration
    @ObservationIgnored
    private let persist: (GentleLoopConfiguration) async throws -> Void
    @ObservationIgnored
    private let sleep: (Duration) async throws -> Void
    @ObservationIgnored
    private var acceptsSubmissions = true
    @ObservationIgnored
    private var pendingRequest: Request?
    @ObservationIgnored
    private var queuedRequest: Request?
    @ObservationIgnored
    private var inFlightRequest: Request?
    @ObservationIgnored
    private var acknowledgedWorkdays: [UUID: WorkdayRule] = [:]
    @ObservationIgnored
    private var failedRequest: Request?
    @ObservationIgnored
    private var debounceTask: Task<Void, Never>?
    @ObservationIgnored
    private var writerTask: Task<Void, Never>?
    @ObservationIgnored
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored
    private var feedbackGeneration: UInt = 0
    #if DEBUG
    @ObservationIgnored
    private var nextInjectedFailure: InjectedFailure?
    #endif

    init(
        debounceDuration: Duration = .milliseconds(
            GentleLoopSettingsLayout.persistenceDebounceMilliseconds
        ),
        currentConfiguration: @escaping () -> GentleLoopConfiguration,
        persist: @escaping (GentleLoopConfiguration) async throws -> Void,
        sleep: @escaping (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        self.debounceDuration = debounceDuration
        self.currentConfiguration = currentConfiguration
        self.persist = persist
        self.sleep = sleep
        Self.activeCoordinators.removeAll { $0.value == nil }
        Self.activeCoordinators.append(WeakReference(self))
    }

    func submit(
        draft: GentleLoopConfigurationDraft,
        domain: Domain
    ) {
        guard acceptsSubmissions else { return }
        pendingRequest = Request(
            draft: draft,
            domains: (pendingRequest?.domains ?? [])
                .union(failedRequest?.domains ?? [])
                .union([domain]),
            workdayIDs: unsettledWorkdayIDs.union(draft.workdays.filter {
                $0.hasValueEdits(since: acknowledgedWorkdays[$0.id])
            }.map(\.id)),
            feedbackGeneration: feedbackGeneration
        )
        failedRequest = nil
        status = .saving
        failedDomains = []
        workdayConflicts = []
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            guard let self else {
                return
            }
            do {
                try await sleep(debounceDuration)
            } catch {
                return
            }
            guard !Task.isCancelled else {
                return
            }
            debounceTask = nil
            queuePendingRequest()
        }
    }

    #if DEBUG
    func injectNextFailure(_ failure: InjectedFailure) {
        nextInjectedFailure = failure
    }
    #endif

    func flush() {
        debounceTask?.cancel()
        debounceTask = nil
        queuePendingRequest()
    }

    func clearSettledStatus() {
        guard status == .saved else {
            return
        }
        status = .idle
    }

    func suppressSettledFeedback() {
        feedbackGeneration &+= 1
        clearSettledStatus()
    }

    func flushAndWait() async {
        flush()
        await waitUntilIdle()
    }

    static func stopAcceptingSubmissions() {
        activeCoordinators.removeAll { $0.value == nil }
        for coordinator in activeCoordinators.compactMap(\.value) { coordinator.acceptsSubmissions = false }
    }

    static func flushAllActive() async {
        activeCoordinators.removeAll { $0.value == nil }
        let coordinators = activeCoordinators.compactMap(\.value)
        for coordinator in coordinators {
            await coordinator.flushAndWait()
        }
    }

    func waitUntilIdle() async {
        guard !hasPendingWork else {
            await withCheckedContinuation { continuation in
                idleWaiters.append(continuation)
            }
            return
        }
    }

    private var hasPendingWork: Bool {
        debounceTask != nil
            || writerTask != nil
            || pendingRequest != nil
            || queuedRequest != nil
    }

    // Keep ownership across a revert until any older queued/in-flight value has
    // finished writing. Value comparison alone loses A→B→A intent.
    private var unsettledWorkdayIDs: Set<UUID> {
        [pendingRequest, queuedRequest, inFlightRequest, failedRequest]
            .compactMap { $0 }
            .filter { $0.domains.contains(.workdays) }
            .reduce(into: []) { $0.formUnion($1.workdayIDs) }
    }

    func rebasingSettingsDraft(
        _ draft: GentleLoopConfigurationDraft,
        from base: GentleLoopConfiguration,
        onto updated: GentleLoopConfiguration
    ) -> GentleLoopConfigurationDraft {
        var rebased = draft.rebasingCadenceEdits(from: base, onto: updated)
        let ownedIDs = unsettledWorkdayIDs
        rebased.workdays = GentleLoopConfigurationDraft(updated).workdays
        rebased.applyWorkdayValues(draft.workdays.filter { day in
            let baseline = [base.workdayRules.first { $0.id == day.id }, acknowledgedWorkdays[day.id]]
                .compactMap { $0 }.max { $0.revision < $1.revision }
            return ownedIDs.contains(day.id) || day.hasValueEdits(since: baseline)
        })
        return rebased
    }

    private func queuePendingRequest() {
        if let pendingRequest {
            queuedRequest = Request(
                draft: pendingRequest.draft,
                domains: (queuedRequest?.domains ?? [])
                    .union(pendingRequest.domains),
                workdayIDs: (queuedRequest?.workdayIDs ?? [])
                    .union(pendingRequest.workdayIDs),
                feedbackGeneration: pendingRequest.feedbackGeneration
            )
            self.pendingRequest = nil
        }
        startWriterIfNeeded()
        resumeIdleWaitersIfNeeded()
    }

    private func startWriterIfNeeded() {
        guard writerTask == nil, queuedRequest != nil else {
            return
        }
        writerTask = Task { [self] in
            await drainWrites()
        }
    }

    private func drainWrites() async {
        while let request = queuedRequest {
            queuedRequest = nil
            inFlightRequest = request
            status = .saving
            if let errorKey = await persist(request) {
                status = .error(errorKey)
                failedDomains = request.domains
                retainFailedRequest(request)
            } else if pendingRequest == nil, queuedRequest == nil {
                failedDomains = []
                workdayConflicts = []
                failedRequest = nil
                status = request.feedbackGeneration == feedbackGeneration
                    ? .saved
                    : .idle
            }
            inFlightRequest = nil
        }
        writerTask = nil
        if queuedRequest != nil {
            startWriterIfNeeded()
        }
        resumeIdleWaitersIfNeeded()
    }

    private func retainFailedRequest(_ request: Request) {
        if let pendingRequest {
            self.pendingRequest = Request(
                draft: pendingRequest.draft,
                domains: pendingRequest.domains.union(request.domains),
                workdayIDs: pendingRequest.workdayIDs.union(request.workdayIDs),
                feedbackGeneration: pendingRequest.feedbackGeneration
            )
            failedRequest = nil
            return
        }
        if let queuedRequest {
            self.queuedRequest = Request(
                draft: queuedRequest.draft,
                domains: queuedRequest.domains.union(request.domains),
                workdayIDs: queuedRequest.workdayIDs.union(request.workdayIDs),
                feedbackGeneration: queuedRequest.feedbackGeneration
            )
            failedRequest = nil
            return
        }
        failedRequest = request
    }

    private func acknowledgeWorkdays(
        from request: Request,
        written configuration: GentleLoopConfiguration
    ) {
        guard request.domains.contains(.workdays) else { return }
        for rule in configuration.workdayRules where request.workdayIDs.contains(rule.id) {
            acknowledgedWorkdays[rule.id] = rule
        }
        let written = GentleLoopConfigurationDraft(configuration).workdays.filter {
            request.workdayIDs.contains($0.id)
        }
        // A completed row must not travel with another still-debounced row.
        queuedRequest = queuedRequest?.acknowledgingWorkdays(written)
        // A queued older revert may still write after this acknowledgement.
        let queuedIDs = queuedRequest.map { $0.domains.contains(.workdays) ? $0.workdayIDs : [] } ?? []
        pendingRequest = pendingRequest?.acknowledgingWorkdays(written, keeping: queuedIDs)
        failedRequest = failedRequest?.acknowledgingWorkdays(written)
        inFlightRequest = inFlightRequest?.acknowledgingWorkdays(written)
    }

    private func persist(_ request: Request) async -> String? {
        #if DEBUG
        if let failure = nextInjectedFailure {
            nextInjectedFailure = nil
            switch failure {
            case .validation:
                return "settings.error.invalid_cadence"
            case .storage:
                return "settings.error.save_failed"
            }
        }
        #endif
        let maximumConflictRetries = 2
        for attempt in 0 ... maximumConflictRetries {
            let current = currentConfiguration()
            var rebased = GentleLoopConfigurationDraft(current)
            if request.domains.contains(.workdays) {
                rebased.applyWorkdayValues(request.draft.workdays.filter {
                    request.workdayIDs.contains($0.id)
                })
            }
            if request.domains.contains(.cadence) {
                rebased.cadence = request.draft.cadence
            }
            if request.domains.contains(.appearance) {
                rebased.appearance = request.draft.appearance
                rebased.iconPalette = request.draft.iconPalette
            }
            if request.domains.contains(.breakExperience) {
                rebased.breakExperience = request.draft.breakExperience
            }
            if request.domains.contains(.interruptionProtection) {
                rebased.interruptionProtection =
                    request.draft.interruptionProtection
            }
            if request.domains.contains(.protectedApplications) {
                rebased.protectedApplications = request.draft.protectedApplications
            }
            if request.domains.contains(.executionPolicy) {
                rebased.defaultStartPolicy = request.draft.defaultStartPolicy
            }
            let candidate: GentleLoopConfiguration
            do {
                candidate = try rebased.configuration()
            } catch {
                return GentleLoopConfigurationPresentation.messageKey(
                    for: error
                )
            }
            guard candidate != current else {
                acknowledgeWorkdays(from: request, written: current)
                return nil
            }
            do {
                try await persist(candidate)
                acknowledgeWorkdays(from: request, written: candidate)
                return nil
            } catch GentleLoopConfigurationApplicationError.conflict
                where attempt < maximumConflictRetries
            {
                await Task.yield()
            } catch let GentleLoopConfigurationStoreError.workdayConflicts(conflicts) {
                workdayConflicts = conflicts
                return "settings.error.workday_conflicts"
            } catch {
                return GentleLoopConfigurationPresentation.messageKey(
                    for: error
                )
            }
        }
        return GentleLoopConfigurationPresentation.messageKey(
            for: GentleLoopConfigurationApplicationError.conflict
        )
    }

    private func resumeIdleWaitersIfNeeded() {
        guard !hasPendingWork else {
            return
        }
        let waiters = idleWaiters
        idleWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume()
        }
    }
}

public enum GentleLoopSettingsAutosaveShutdown {
    @MainActor
    public static func stopAcceptingSubmissions() {
        GentleLoopSettingsAutosaveCoordinator.stopAcceptingSubmissions()
    }

    @MainActor
    public static func flushAndWait() async {
        await GentleLoopSettingsAutosaveCoordinator.flushAllActive()
    }
}

public enum GentleLoopAutosaveAwareActionDispatcher {
    @MainActor
    public static func send(
        _ action: AppAction,
        flushAutosave: @MainActor () async -> Void = {
            await GentleLoopSettingsAutosaveShutdown.flushAndWait()
        },
        sendToStore: @MainActor (AppAction) async -> [PlatformEffect]
    ) async -> [PlatformEffect] {
        if action == .quit {
            await flushAutosave()
        }
        return await sendToStore(action)
    }
}

public struct GentleLoopSettingsView: View {
    private let store: GentleLoopAppStore
    private var historyOnly = false
    @State private var history = HistorySettingsModel()

    @State private var baseConfiguration: GentleLoopConfiguration
    @State private var draft: GentleLoopConfigurationDraft
    @State private var selection: GentleLoopSettingsDestination =
        GentleLoopSettingsLayout.defaultDestination
    @State private var autosave: GentleLoopSettingsAutosaveCoordinator
    @State private var detailScrollPosition = ScrollPosition(y: 0)
    @State private var detailScrollMetrics =
        GentleLoopSettingsScrollMetrics()
    @State private var supportPreview = ""
    @State private var showsSupportPreview = false
    @State private var exportsSupportAfterPreview = false
    @State private var showsSupportExporter = false
    @State private var supportDocument:
        SupportDiagnosticsDocument?
    @State private var supportExportError = ""
    @State private var showsSupportExportError = false
    @State private var launchAtLoginEnabled: Bool
    @State private var launchAtLoginFeedbackKey: String?
    @State private var showsResetConfirmation = false
    @State private var showsResetError = false
    @State private var showsResetRecoveryRequired = false
    @State private var isResetting = false

    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    public init(store: GentleLoopAppStore) {
        self.store = store
        _history = State(initialValue: store.makeHistorySettingsModel())
        _baseConfiguration = State(
            initialValue: store.configuration
        )
        _draft = State(
            initialValue: GentleLoopConfigurationDraft(
                store.configuration
            )
        )
        _autosave = State(initialValue:
            GentleLoopSettingsAutosaveCoordinator(
                currentConfiguration: { store.configuration },
                persist: { configuration in
                    try await store.updateConfiguration(configuration)
                }
            )
        )
        _launchAtLoginEnabled = State(
            initialValue: store.launchAtLoginEnabled
        )
        _launchAtLoginFeedbackKey = State(initialValue: nil)
    }

    #if DEBUG
    init(store: GentleLoopAppStore, historyExample: HistorySettingsModel) {
        self.init(store: store)
        historyOnly = true
        _history = State(initialValue: historyExample)
        _selection = State(initialValue: .dataAndHistory)
    }
    #endif

    // Three steps, because one chain of all these modifiers takes the compiler
    // ten seconds to type-check.
    public var body: some View {
        observedLayout
        .sheet(
            isPresented: $showsSupportPreview,
            onDismiss: prepareSupportExportAfterPreview
        ) {
            supportPreviewSheet
        }
        .fileExporter(
            isPresented: $showsSupportExporter,
            document: supportDocument,
            contentType: .plainText,
            defaultFilename: "gentle-loop-support-diagnostics"
        ) { result in
            supportDocument = nil
            if case let .failure(error) = result {
                supportExportError = error.localizedDescription
                showsSupportExportError = true
            }
        }
        .alert(
            L10n.string("settings.support.export_error"),
            isPresented: $showsSupportExportError
        ) {
            Button(L10n.string("common.ok"), role: .cancel) {}
        } message: {
            Text(supportExportError)
        }
        .confirmationDialog(
            L10n.string("settings.reset.confirmation.title"),
            isPresented: $showsResetConfirmation,
            titleVisibility: .visible
        ) {
            Button(
                L10n.string("settings.reset.confirmation.action"),
                role: .destructive
            ) {
                resetGentleLoop()
            }
            Button(L10n.string("common.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.string("settings.reset.confirmation.message"))
        }
        .alert(
            L10n.string("settings.reset.error.title"),
            isPresented: $showsResetError
        ) {
            Button(L10n.string("common.ok"), role: .cancel) {}
        } message: {
            Text(L10n.string("settings.reset.error.message"))
        }
        .alert(
            L10n.string("settings.reset.recovery.title"),
            isPresented: $showsResetRecoveryRequired
        ) {
            Button(L10n.string("common.ok"), role: .cancel) {}
        } message: {
            Text(L10n.string("settings.reset.recovery.message"))
        }
    }

    private var layout: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(
                    width: GentleLoopSettingsLayout.sidebarWidth
                )

            Divider()

            detailArea
        }
        .frame(
            minWidth: GentleLoopSettingsWindowMetrics
                .minimumContentSize.width,
            idealWidth: GentleLoopSettingsWindowMetrics
                .defaultContentSize.width,
            minHeight: GentleLoopSettingsWindowMetrics
                .minimumContentSize.height,
            idealHeight: GentleLoopSettingsWindowMetrics
                .defaultContentSize.height
        )
    }

    private var observedLayout: some View {
        layout
        .onChange(of: store.configuration) { oldValue, newValue in
            guard oldValue != newValue else {
                return
            }
            let preserveEdits = hasUnsavedSettingsChanges
            let rebased = autosave.rebasingSettingsDraft(
                draft,
                from: baseConfiguration,
                onto: newValue
            )
            baseConfiguration = newValue
            draft = rebased
            if !preserveEdits {
                autosave.clearSettledStatus()
            }
        }
        .onChange(of: draft.workdays) { _, _ in
            scheduleDraftPersistence(domain: .workdays)
        }
        .onChange(of: draft.cadence) { _, _ in
            scheduleDraftPersistence(domain: .cadence)
        }
        .onChange(of: draft.appearance) { _, _ in
            scheduleDraftPersistence(domain: .appearance)
        }
        .onChange(of: draft.iconPalette) { _, _ in
            scheduleDraftPersistence(domain: .appearance)
        }
        .onChange(of: draft.breakExperience) { _, _ in
            scheduleDraftPersistence(domain: .breakExperience)
        }
        .onChange(of: draft.protectedApplications) { _, _ in
            scheduleDraftPersistence(domain: .protectedApplications)
        }
        .onChange(of: draft.interruptionProtection) { _, _ in
            scheduleDraftPersistence(domain: .interruptionProtection)
        }
        .onChange(of: draft.defaultStartPolicy) { _, _ in
            scheduleDraftPersistence(domain: .executionPolicy)
        }
        .onChange(of: selection) { _, _ in
            autosave.suppressSettledFeedback()
            detailScrollPosition.scrollTo(y: 0)
        }
        .onKeyPress(keys: [.pageUp, .pageDown]) { keyPress in
            scrollDetailPage(for: keyPress.key)
        }
        .onAppear {
            launchAtLoginEnabled = store.launchAtLoginEnabled
        }
        .onDisappear {
            autosave.flush()
        }
    }

    private var sidebar: some View {
        List(
            historyOnly ? [.dataAndHistory] : GentleLoopSettingsLayout.destinations,
            selection: sidebarSelection
        ) { destination in
            Label(
                L10n.string(destination.titleKey),
                systemImage: destination.systemImage
            )
            .tag(destination)
        }
        .listStyle(.sidebar)
    }

    private var sidebarSelection:
        Binding<GentleLoopSettingsDestination?>
    {
        Binding(
            get: { selection },
            set: { newValue in
                guard let newValue else {
                    return
                }
                selection = newValue
            }
        )
    }

    private var detailArea: some View {
        VStack(spacing: 0) {
            pageHeader

            Divider()

            pageContent
                .scrollPosition($detailScrollPosition)
                .onScrollGeometryChange(
                    for: GentleLoopSettingsScrollMetrics.self
                ) { geometry in
                    GentleLoopSettingsScrollMetrics(
                        offsetY: geometry.contentOffset.y,
                        contentHeight: geometry.contentSize.height,
                        containerHeight: geometry.containerSize.height
                    )
                } action: { _, metrics in
                    detailScrollMetrics = metrics
                }
        }
    }

    private var pageHeader: some View {
        HStack(spacing: 12) {
            Text(L10n.string(selection.titleKey))
                .font(.title3.weight(.semibold))
                .lineLimit(1)

            Spacer(minLength: 12)

            autosaveStatus
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var autosaveStatus: some View {
        Group {
            switch autosave.status {
            case .idle:
                EmptyView()
            case .saving:
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(
                        Text("\(L10n.string("settings.save"))…")
                    )
                    .accessibilityAddTraits(.updatesFrequently)
            case .saved:
                autosaveStatusLabel(
                    key: "settings.saved",
                    systemImage: "checkmark.circle.fill",
                    color: .green
                )
            case let .error(key):
                autosaveStatusLabel(
                    text: autosaveErrorSummary(key: key),
                    systemImage: "exclamationmark.triangle.fill",
                    color: .red
                )
            }
        }
        .task(id: autosave.status) {
            guard autosave.status == .saved else {
                return
            }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else {
                return
            }
            autosave.clearSettledStatus()
        }
    }

    private func autosaveStatusLabel(
        key: String,
        systemImage: String,
        color: Color
    ) -> some View {
        autosaveStatusLabel(
            text: L10n.string(key),
            systemImage: systemImage,
            color: color
        )
    }

    private func autosaveStatusLabel(
        text: String,
        systemImage: String,
        color: Color
    ) -> some View {
        Label(
            text,
            systemImage: systemImage
        )
        .font(.caption)
        .foregroundStyle(color)
        .lineLimit(2)
        .accessibilityAddTraits(.updatesFrequently)
    }

    @ViewBuilder
    private var pageContent: some View {
        switch selection {
        case .general:
            cadenceForm
        case .schedule:
            scheduleForm
        case .appearance:
            appearanceForm
        case .protection:
            protectionForm
        case .support:
            supportForm
        case .dataAndHistory:
            HistorySettingsView(model: history)
        }
    }

    private var scheduleForm: some View {
        Form {
            autosaveInlineError(for: .workdays)
            if !autosave.workdayConflicts.isEmpty {
                Section("Conflicting planned blocks") {
                    ForEach(autosave.workdayConflicts) { conflict in
                        ForEach(conflict.blocks) { block in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(ScheduleBlockInspector.title(block)).font(.headline)
                                Text("\(conflict.date.storageKey) · \(ScheduleBlockInspector.timeRange(block.startMinute, block.endMinute))")
                                    .foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                .accessibilityIdentifier("settings.schedule.conflicts")
            }
            ScheduleConfigurationView(
                workdays: $draft.workdays,
                timeZoneIdentifier: store.selectedPlanTimeZone.identifier
            )
            autosaveInlineError(for: .executionPolicy)
            remindersSection
        }
        .formStyle(.grouped)
    }

    /// Default start policy (configuration autosave) and today's pause
    /// (device-local, never part of the configuration).
    private var remindersSection: some View {
        Section {
            Picker("Default start", selection: $draft.defaultStartPolicy) {
                Text("Ask First").tag(SelectedDayPlanStartPolicy.askFirst)
                Text("Auto Start").tag(SelectedDayPlanStartPolicy.automatic)
            }
            .accessibilityIdentifier("settings.schedule.default-start-policy")
            Text("Used by every block that has no start setting of its own.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            RemindersPausedTodayToggle(store: store.remindersPause)
            if let notifications = store.promptNotifications {
                PromptNotificationsRow(notifications: notifications)
            }
        } header: {
            Text("Reminders")
        }
    }

    private var cadenceForm: some View {
        Form {
            autosaveInlineError(for: .cadence)

            #if DEBUG
            // Off unless asked for, because the build script in the README
            // makes a Debug build.
            if ProcessInfo.processInfo.environment["GL_SETTINGS_FAILURE_TESTING"] == "1" {
                Section("Internal Save-State Testing") {
                    Button("Show validation failure") {
                        triggerAutosaveFailure(.validation)
                    }
                    Button("Show local write failure") {
                        triggerAutosaveFailure(.storage)
                    }
                    Text("These controls test error presentation without changing saved data.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            #endif

            Section {
                Text(L10n.string("settings.cadence.subtitle"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                cadenceStepper(
                    titleKey: "settings.focus",
                    value: $draft.cadence.focusMinutes,
                    range: 5...180,
                    step: 5
                )
                cadenceStepper(
                    titleKey: "settings.short_rest",
                    value: $draft.cadence.shortRestMinutes,
                    range: 5...60,
                    step: 5
                )
                cadenceStepper(
                    titleKey: "settings.long_rest",
                    value: $draft.cadence.longRestMinutes,
                    range: 10...120,
                    step: 5
                )

                LabeledContent(
                    L10n.string("settings.long_rest_after")
                ) {
                    Stepper(
                        value: $draft.cadence
                            .longRestAfterFocusCount,
                        in: 1...8
                    ) {
                        Text(L10n.focusIntervals(
                            draft.cadence.longRestAfterFocusCount
                        ))
                        .monospacedDigit()
                    }
                }

                LabeledContent(L10n.string("settings.heads_up")) {
                    Stepper(
                        value: $draft.cadence.headsUpSeconds,
                        in: 0...120,
                        step: 5
                    ) {
                        Text(L10n.seconds(
                            draft.cadence.headsUpSeconds
                        ))
                        .monospacedDigit()
                    }
                }
            } header: {
                Text(L10n.string("settings.cadence"))
            } footer: {
                // True only while no workday is enabled (today's window,
                // a date override or a recurring day): the cadence then
                // has nowhere to run.
                if !store.workdayIsEnabled {
                    Text(L10n.string("settings.foundation_notice"))
                }
            }
        }
        .formStyle(.grouped)
    }

    private var appearanceForm: some View {
        Form {
            autosaveInlineError(for: .appearance)
            autosaveInlineError(for: .breakExperience)

            Section(L10n.string("settings.appearance")) {
                Picker(
                    L10n.string("settings.appearance.mode"),
                    selection: $draft.appearance
                ) {
                    ForEach(GentleLoopAppearance.allCases, id: \.self) { appearance in
                        Text(L10n.string(appearance.titleKey))
                            .tag(appearance)
                    }
                }
                .accessibilityIdentifier(AccessibilityID.settingsAppearance)

                Text(L10n.string("settings.appearance.detail"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                // Applies immediately and device-locally; it bypasses
                // configuration autosave so schedule and history data are
                // never rewritten.
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.string("settings.icon_style"))
                    GentleLoopIconStylePicker(
                        preference: store.iconPreference
                    )
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(L10n.string("settings.icon_style.detail"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                LabeledContent(
                    L10n.string("settings.scene"),
                    value: L10n.string("settings.daylight_current")
                )
                Text(L10n.string("settings.ambience_privacy"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(L10n.string("settings.presentation.title")) {
                Picker(
                    L10n.string("settings.presentation.style"),
                    selection:
                        $draft.breakExperience.enforcementStyle
                ) {
                    Text(L10n.string("onboarding.style.gentle"))
                        .tag(BreakEnforcementStyle.gentle)
                    Text(L10n.string("onboarding.style.immersive"))
                        .tag(BreakEnforcementStyle.immersive)
                }

                Toggle(
                    L10n.string("settings.presentation.sound"),
                    isOn: $draft.breakExperience.soundEnabled
                )

                Picker(
                    L10n.string("settings.presentation.displays"),
                    selection:
                        $draft.breakExperience.displaySelection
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

                Text(L10n.string("settings.presentation.detail"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(L10n.string("settings.startup.title")) {
                Toggle(
                    L10n.string("settings.startup.login"),
                    isOn: launchAtLoginBinding
                )
                if let launchAtLoginFeedbackKey {
                    Text(L10n.string(launchAtLoginFeedbackKey))
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var protectionForm: some View {
        Form {
            autosaveInlineError(for: .protectedApplications)
            ProtectedApplicationsSection(
                selections: $draft.protectedApplications
            )
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func autosaveInlineError(
        for domain: GentleLoopSettingsAutosaveCoordinator.Domain
    ) -> some View {
        if case let .error(key) = autosave.status,
           autosave.failedDomains.contains(domain)
        {
            Section {
                Label(
                    L10n.string(key),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func autosaveErrorSummary(key _: String) -> String {
        let destination = errorDestination
        return GentleLoopSettingsAutosavePresentation.headerMessage(
            destination: L10n.string(destination.titleKey),
            failureTitle: L10n.string("settings.error.header")
        )
    }

    private var errorDestination: GentleLoopSettingsDestination {
        if autosave.failedDomains.contains(.workdays)
            || autosave.failedDomains.contains(.executionPolicy) {
            return .schedule
        }
        if autosave.failedDomains.contains(.cadence) {
            return .general
        }
        if autosave.failedDomains.contains(.appearance)
            || autosave.failedDomains.contains(.breakExperience) {
            return .appearance
        }
        return .protection
    }

    private var supportForm: some View {
        Form {
            Section {
                Text(L10n.string("settings.support.detail"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button(L10n.string("settings.support.preview")) {
                    Task {
                        supportPreview = await store
                            .diagnostics
                            .supportExportPreview()
                        showsSupportPreview = true
                    }
                }
                .accessibilityIdentifier(
                    AccessibilityID.settingsSupportPreview
                )
            } header: {
                Text(L10n.string("settings.support.title"))
            } footer: {
                Text(L10n.string("settings.support.footer"))
            }

            Section(L10n.string("settings.privacy.title")) {
                Text(L10n.string("settings.privacy.detail"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                Text(L10n.string("settings.reset.detail"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button(
                    L10n.string("settings.reset.action"),
                    role: .destructive
                ) {
                    showsResetConfirmation = true
                }
                .disabled(isResetting)
                .accessibilityIdentifier(
                    AccessibilityID.settingsReset
                )
            } header: {
                Text(L10n.string("settings.reset.title"))
            }
        }
        .formStyle(.grouped)
    }

    private var supportPreviewSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.string("settings.support.preview_title"))
                .font(.title2.weight(.semibold))
            Text(L10n.string("settings.support.preview_detail"))
                .font(.callout)
                .foregroundStyle(.secondary)

            TextEditor(text: .constant(supportPreview))
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 280)
                .accessibilityIdentifier(
                    AccessibilityID.settingsSupportPreviewContent
                )

            HStack {
                Spacer()
                Button(L10n.string("common.cancel")) {
                    exportsSupportAfterPreview = false
                    showsSupportPreview = false
                }
                Button(L10n.string("settings.support.save_copy")) {
                    exportsSupportAfterPreview = true
                    showsSupportPreview = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 600, height: 440)
    }

    private func prepareSupportExportAfterPreview() {
        guard exportsSupportAfterPreview else {
            return
        }
        exportsSupportAfterPreview = false
        supportDocument = SupportDiagnosticsDocument(
            content: supportPreview
        )
        showsSupportExporter = true
    }

    private func resetGentleLoop() {
        isResetting = true
        Task { @MainActor in
            await autosave.flushAndWait()
            let effects = await store.send(.resetGentleLoop)
            isResetting = false
            guard effects.contains(.openOnboarding) else {
                if store.resetRecoveryRequiresRelaunch {
                    showsResetRecoveryRequired = true
                } else {
                    showsResetError = true
                }
                return
            }
            guard let window = AppPresentationPolicy.window(
                for: .openOnboarding
            ) else {
                showsResetError = true
                return
            }
            dismiss()
            openWindow(id: window.rawValue)
        }
    }

    private func cadenceStepper(
        titleKey: String,
        value: Binding<Int>,
        range: ClosedRange<Int>,
        step: Int
    ) -> some View {
        LabeledContent(L10n.string(titleKey)) {
            Stepper(
                L10n.abbreviatedMinutes(value.wrappedValue),
                value: value,
                in: range,
                step: step
            )
            .monospacedDigit()
        }
    }

    private func scheduleDraftPersistence(
        domain: GentleLoopSettingsAutosaveCoordinator.Domain
    ) {
        autosave.submit(draft: draft, domain: domain)
    }

    #if DEBUG
    private func triggerAutosaveFailure(
        _ failure: GentleLoopSettingsAutosaveCoordinator.InjectedFailure
    ) {
        autosave.injectNextFailure(failure)
        autosave.submit(draft: draft, domain: .cadence)
        autosave.flush()
    }
    #endif

    private func scrollDetailPage(
        for key: KeyEquivalent
    ) -> KeyPress.Result {
        let direction: GentleLoopSettingsScrollPaging.Direction
        switch key {
        case .pageUp:
            direction = .up
        case .pageDown:
            direction = .down
        default:
            return .ignored
        }
        let targetY = GentleLoopSettingsScrollPaging.targetY(
            currentY: detailScrollMetrics.offsetY,
            contentHeight: detailScrollMetrics.contentHeight,
            containerHeight: detailScrollMetrics.containerHeight,
            direction: direction
        )
        detailScrollPosition.scrollTo(y: targetY)
        return .handled
    }

    private var hasUnsavedSettingsChanges: Bool {
        let baseDraft =
            GentleLoopConfigurationDraft(baseConfiguration)
        return draft.cadence != baseDraft.cadence
            || draft.workdays != baseDraft.workdays
            || draft.interruptionProtection
                != baseDraft.interruptionProtection
            || draft.protectedApplications != baseDraft.protectedApplications
            || draft.breakExperience != baseDraft.breakExperience
            || draft.appearance != baseDraft.appearance
            || draft.iconPalette != baseDraft.iconPalette
            || draft.defaultStartPolicy != baseDraft.defaultStartPolicy
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { launchAtLoginEnabled },
            set: { enabled in
                do {
                    try store.setLaunchAtLoginEnabled(enabled)
                    launchAtLoginEnabled =
                        store.launchAtLoginEnabled
                    launchAtLoginFeedbackKey = nil
                } catch {
                    launchAtLoginEnabled =
                        store.launchAtLoginEnabled
                    launchAtLoginFeedbackKey =
                        "settings.startup.error"
                }
            }
        )
    }

}

private struct SupportDiagnosticsDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText]

    let content: String

    init(content: String) {
        self.content = content
    }

    init(configuration: ReadConfiguration) throws {
        content = configuration.file.regularFileContents.flatMap {
            String(data: $0, encoding: .utf8)
        } ?? ""
    }

    func fileWrapper(
        configuration: WriteConfiguration
    ) throws -> FileWrapper {
        FileWrapper(
            regularFileWithContents:
                content.data(using: .utf8) ?? Data()
        )
    }
}
