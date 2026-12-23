import AppKit
import CoreGraphics
import Foundation

import GentleLoopCore

public struct ProtectionApplicationDescriptor:
    Equatable,
    Identifiable,
    Sendable
{
    public let bundleIdentifier: String
    public let localizedName: String

    public var id: String {
        bundleIdentifier
    }

    public init(
        bundleIdentifier: String,
        localizedName: String
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.localizedName = localizedName
    }
}

/// Publishes only application-activation boundaries. It never observes key
/// content, pointer paths, windows, URLs, audio, camera, or screen pixels.
@MainActor
public final class SystemInterruptionProtectionMonitor: NSObject {
    public var onContextChanged:
        (@MainActor () async -> Void)?

    private let workspace: NSWorkspace
    private let notificationCenter: NotificationCenter
    nonisolated(unsafe) private var observerToken: NSObjectProtocol?

    public override convenience init() {
        self.init(workspace: .shared)
    }

    init(workspace: NSWorkspace) {
        self.workspace = workspace
        notificationCenter = workspace.notificationCenter
        super.init()
        observerToken = notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.publishContextChange()
            }
        }
    }

    deinit {
        if let observerToken {
            notificationCenter.removeObserver(observerToken)
        }
    }

    public func inputs() -> InterruptionProtectionInputs {
        InterruptionProtectionInputs(
            frontmostBundleIdentifier:
                workspace.frontmostApplication?.bundleIdentifier,
            // Conditional no-content detectors are release-disabled until
            // their signed, sandboxed evidence profiles pass.
            conditionalContext: nil
        )
    }

    public func runningApplications()
        -> [ProtectionApplicationDescriptor]
    {
        var seen = Set<String>()
        return workspace.runningApplications
            .compactMap { application in
                guard
                    application.activationPolicy == .regular,
                    let bundleIdentifier =
                        application.bundleIdentifier,
                    !bundleIdentifier.isEmpty,
                    seen.insert(bundleIdentifier).inserted
                else {
                    return nil
                }
                return ProtectionApplicationDescriptor(
                    bundleIdentifier: bundleIdentifier,
                    localizedName:
                        application.localizedName
                            ?? bundleIdentifier
                )
            }
            .sorted {
                $0.localizedName.localizedCaseInsensitiveCompare(
                    $1.localizedName
                ) == .orderedAscending
            }
    }

    /// `kCGAnyInputEventType`, which the C macro defines as
    /// `((CGEventType)(~0))` and Swift does not import. Asking for `.null`
    /// instead reads roughly the time since boot, not since the last input,
    /// so every reading looked idle.
    static let anyInputEventType = CGEventType(rawValue: ~0)!

    /// Seconds since the last keyboard, pointer or other input event.
    public static func systemIdleDuration() -> TimeInterval? {
        systemIdleDuration(
            secondsSinceLastEvent:
                CGEventSource.secondsSinceLastEventType(_:eventType:)
        )
    }

    static func systemIdleDuration(
        secondsSinceLastEvent: (
            CGEventSourceStateID,
            CGEventType
        ) -> CFTimeInterval
    ) -> TimeInterval? {
        let duration = secondsSinceLastEvent(
            .combinedSessionState,
            anyInputEventType
        )
        guard duration.isFinite, duration >= 0 else {
            return nil
        }
        return duration
    }

    private func publishContextChange() {
        guard let onContextChanged else {
            return
        }
        Task { @MainActor in
            await onContextChanged()
        }
    }
}
