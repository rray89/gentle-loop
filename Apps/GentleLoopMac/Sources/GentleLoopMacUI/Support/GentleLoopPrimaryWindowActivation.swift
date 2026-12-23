import AppKit

/// The menu-bar entry owns one imperative responsibility: raise the existing
/// primary SwiftUI window when it exists. SwiftUI still owns first creation.
@MainActor
public enum GentleLoopPrimaryWindowActivation {
    private static let primaryWindowIdentifier = NSUserInterfaceItemIdentifier("today")

    public static func existingPrimaryWindow(
        in windows: [NSWindow] = NSApp.windows
    ) -> NSWindow? {
        windows.first { window in
            window.identifier == primaryWindowIdentifier
        }
    }

    @discardableResult
    public static func activateExistingPrimaryWindow() -> Bool {
        guard let window = existingPrimaryWindow() else {
            return false
        }
        NSApp.activate(ignoringOtherApps: true)
        window.deminiaturize(nil)
        window.makeKeyAndOrderFront(nil)
        return true
    }
}
