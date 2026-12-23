import AppKit
import SwiftUI

/// Window-scoped event interception prevents a dirty outside click (including
/// navigation/window close) from discarding the editor before SwiftUI can ask.
/// No Tab, Return or Delete bindings are installed.
struct ScheduleInspectorInteractionBoundary: NSViewRepresentable {
    let editor: ScheduleBlockInspector?
    var hasNavigationOwner = false
    let close: () -> Bool
    let save: () -> Void

    func makeNSView(context: Context) -> BoundaryView { BoundaryView() }
    func updateNSView(_ view: BoundaryView, context: Context) {
        view.editor = editor; view.close = close; view.save = save
        view.hasNavigationOwner = hasNavigationOwner
        let message = editor?.persistenceError ?? editor?.validationMessage
        if view.lastAnnouncement != message {
            view.lastAnnouncement = message
            if let message {
                NSAccessibility.post(element: view, notification: .announcementRequested,
                                     userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
            }
        }
    }
    static func dismantleNSView(_ view: BoundaryView, coordinator: ()) { view.stop() }

    final class BoundaryView: NSView {
        var editor: ScheduleBlockInspector?
        var hasNavigationOwner = false
        var close: () -> Bool = { true }
        var save: () -> Void = {}
        var lastAnnouncement: String?
        private var monitor: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self] event in
                guard let self, let editor = self.editor, event.window === self.window else { return event }
                if event.type == .keyDown {
                    if event.keyCode == 53 { _ = self.close(); return nil }
                    if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "s" {
                        if editor.confirmation == nil { self.save() }
                        return nil
                    }
                    if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "w" {
                        return self.close() ? event : nil
                    }
                    return event
                }
                let point = self.convert(event.locationInWindow, from: nil)
                if editor.confirmation != nil {
                    if !self.bounds.contains(point) { _ = self.close(); return nil }
                    return event // the full-page confirmation backdrop owns its clicks
                }
                // The parent sidebar owns departure actions. Let the native
                // button run so a confirmed discard can finish that navigation.
                if self.hasNavigationOwner, point.x < self.bounds.minX,
                   (self.bounds.minY...self.bounds.maxY).contains(point.y) { return event }
                let inspector = CGRect(x: max(0, self.bounds.width - 320), y: 0, width: 320, height: self.bounds.height)
                if !inspector.contains(point) { return self.close() ? event : nil }
                return event
            }
        }
        func stop() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
    }
}
