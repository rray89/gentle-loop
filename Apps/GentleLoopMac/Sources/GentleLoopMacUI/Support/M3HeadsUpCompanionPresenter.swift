import AppKit
import SwiftUI

import GentleLoopCore

public enum M3HeadsUpCompanionResult: Equatable, Sendable {
    case notPresented
    case shown
    case noPointerContext
    case noSafePlacement
    case panelUnavailable
}

/// The companion has no action surface. Implementations may show it only when
/// the observation positively confirms an unlocked, active user session.
@MainActor
public protocol M3HeadsUpCompanionPresenting: AnyObject {
    func present(_ deadline: M3NextDeadline) -> M3HeadsUpCompanionResult
    func dismiss()
}

/// Owns one companion expiry event independently from the coordinator's one
/// scheduled plan deadline.
@MainActor
final class M3HeadsUpCompanionTimeout {
    private let clock: () -> Date
    private let scheduler: any M3DeadlineScheduling
    private var activeToken: UUID?
    private var activeIdentity: M3DeadlineIdentity?

    init(clock: @escaping () -> Date, scheduler: any M3DeadlineScheduling) {
        self.clock = clock
        self.scheduler = scheduler
    }

    func start(
        for identity: M3DeadlineIdentity,
        onTimeout: @escaping @MainActor () -> Void
    ) {
        cancel()
        let token = UUID()
        activeToken = token
        activeIdentity = identity
        scheduler.schedule(
            at: clock().addingTimeInterval(2),
            token: token
        ) { [weak self] firedToken in
            guard let self,
                  self.activeToken == firedToken,
                  self.activeIdentity == identity
            else {
                return
            }
            self.activeToken = nil
            self.activeIdentity = nil
            onTimeout()
        }
    }

    func cancel() {
        scheduler.cancel()
        activeToken = nil
        activeIdentity = nil
    }
}

/// Two-second pointer-adjacent companion using the production nonactivating
/// panel host and its display-clamped geometry.
@MainActor
public final class M3HeadsUpCompanionPresentationCoordinator:
    M3HeadsUpCompanionPresenting
{
    private let pointerContext: () -> SelectedDayPlanReminderPointerContext?
    private let timeout: M3HeadsUpCompanionTimeout
    private var panel: NSPanel?
    private var currentIdentity: M3DeadlineIdentity?

    public convenience init() {
        self.init(
            pointerContext: Self.livePointerContext,
            clock: Date.init,
            timeoutScheduler: M3DispatchDeadlineScheduler()
        )
    }

    init(
        pointerContext: @escaping () -> SelectedDayPlanReminderPointerContext?,
        clock: @escaping () -> Date,
        timeoutScheduler: any M3DeadlineScheduling
    ) {
        self.pointerContext = pointerContext
        timeout = M3HeadsUpCompanionTimeout(
            clock: clock,
            scheduler: timeoutScheduler
        )
    }

    @discardableResult
    public func present(_ deadline: M3NextDeadline) -> M3HeadsUpCompanionResult {
        dismiss()
        guard let pointerContext = pointerContext() else {
            return .noPointerContext
        }
        let size = SelectedDayPlanReminderSurfaceLayout.companionSize(for: .headsUp)
        guard let frame = SelectedDayPlanReminderSurfaceLayout.companionFrame(
            pointer: pointerContext.pointer,
            visibleFrame: pointerContext.visibleFrame,
            size: size
        ) else {
            return .noSafePlacement
        }

        let panel = SelectedDayPlanReminderPanelHost.makePanel(frame: frame)
        SelectedDayPlanReminderPanelHost.install(
            content: AnyView(M3HeadsUpCompanionView(occurrence: deadline.occurrence)),
            in: panel,
            frame: frame
        )
        SelectedDayPlanReminderPanelHost.configureInteraction(
            for: .quickHeadsUp,
            in: panel
        )
        panel.orderFrontRegardless()
        guard panel.isVisible else {
            panel.orderOut(nil)
            return .panelUnavailable
        }

        self.panel = panel
        currentIdentity = deadline.identity
        timeout.start(for: deadline.identity) { [weak self] in
            self?.hidePanel()
        }
        return .shown
    }

    public func dismiss() {
        timeout.cancel()
        hidePanel()
    }

    private func hidePanel() {
        currentIdentity = nil
        panel?.orderOut(nil)
        panel = nil
    }

    private static func livePointerContext() -> SelectedDayPlanReminderPointerContext? {
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: {
            $0.frame.contains(pointer)
        }) else {
            return nil
        }
        return SelectedDayPlanReminderPointerContext(
            pointer: pointer,
            visibleFrame: screen.visibleFrame
        )
    }
}

private struct M3HeadsUpCompanionView: View {
    let occurrence: M3PlannedOccurrence

    private var title: String {
        switch occurrence.kind {
        case .focus: "Focus starts soon"
        case .rest: "Rest starts soon"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: occurrence.kind == .focus ? "scope" : "cup.and.saucer")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text("Your next scheduled block is coming up.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 13))
        .overlay {
            RoundedRectangle(cornerRadius: 13)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
    }
}
