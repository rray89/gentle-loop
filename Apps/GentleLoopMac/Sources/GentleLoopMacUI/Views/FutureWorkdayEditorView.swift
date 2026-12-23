import AppKit
import SwiftUI

struct FutureWorkdayEditorView: View {
    @Bindable var editor: FutureWorkdayEditor
    let close: () -> Void
    let discard: () -> Void
    let save: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Workday").font(.title2.weight(.semibold))
                        Text(editor.dateLabel).font(.headline)
                        Text("Applies only to this date.").foregroundStyle(.secondary)
                        Text(editor.snapshot.timeZone.identifier).font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("Track this date", isOn: $editor.draft.isEnabled)
                        .toggleStyle(.switch)
                        .disabled(editor.startIsFixed)
                        .accessibilityIdentifier("schedule.workday.enabled")
                    if editor.draft.isEnabled {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Start").font(.headline)
                            ScheduleTimeField(input: $editor.draft.start, label: "Start", error: editor.validationMessage, prefix: "schedule.workday")
                                .disabled(editor.startIsFixed)
                            if editor.startIsFixed {
                                Text("Today’s Workday has started, so its start stays as it is. You can still move its end.")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("schedule.workday.start-fixed")
                            }
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            Text("End").font(.headline)
                            ScheduleEndTimeField(input: $editor.draft.end, endsAtDayBoundary: $editor.draft.endsAtDayBoundary,
                                                 dateLabel: editor.dateLabel, followingDateLabel: editor.followingDateLabel,
                                                 error: editor.validationMessage, prefix: "schedule.workday")
                        }
                    } else {
                        Text("Not tracked. No Workday will run on this date.").foregroundStyle(.secondary)
                    }
                    if let message = editor.validationMessage {
                        Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                            .accessibilityIdentifier("schedule.workday.validation")
                    }
                    ForEach(editor.conflicts) { block in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(ScheduleBlockInspector.title(block)).font(.headline)
                            Text(ScheduleBlockInspector.timeRange(block.startMinute, block.endMinute)).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if let message = editor.persistenceError {
                        Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                            .accessibilityIdentifier("schedule.workday.persistence-error")
                    }
                    if editor.requiresReload {
                        Button("Reload latest schedule") { editor.reload() }
                            .accessibilityIdentifier("schedule.workday.reload")
                    }
                }
                .padding(24)
                .disabled(editor.isReadOnly)
            }
            Divider()
            HStack {
                Spacer()
                Button(editor.isReadOnly ? "Close" : "Cancel", action: close)
                    .accessibilityIdentifier("schedule.workday.cancel")
                if !editor.isReadOnly {
                    Button("Save", action: save).buttonStyle(.borderedProminent)
                        .disabled(!editor.canSave).accessibilityIdentifier("schedule.workday.save")
                }
            }
            .controlSize(.large).padding(18)
        }
        .frame(width: 420, height: 540)
        .disabled(editor.showsDiscard)
        .overlay {
            if editor.showsDiscard {
                WorkdayDiscardConfirmation(keepEditing: { editor.showsDiscard = false }, discard: discard).disabled(false)
            }
        }
        .background(WorkdayEditorInteractionBoundary(message: editor.persistenceError ?? editor.validationMessage,
                                                     close: close, save: { if !editor.showsDiscard { save() } }))
        .interactiveDismissDisabled(true)
        .accessibilityIdentifier("schedule.workday.editor")
        .onChange(of: editor.draft) { if !editor.requiresReload { editor.persistenceError = nil } }
    }
}

private struct WorkdayDiscardConfirmation: View {
    let keepEditing: () -> Void
    let discard: () -> Void
    @FocusState private var focused: Bool
    var body: some View {
        ZStack {
            Color.black.opacity(0.08).contentShape(Rectangle()).onTapGesture(perform: keepEditing)
            VStack(alignment: .leading, spacing: 16) {
                Text("Discard changes?").font(.headline)
                Text("Your unsaved changes to this Workday will be lost.")
                HStack {
                    Spacer()
                    Button("Keep Editing", action: keepEditing).focused($focused)
                    Button("Discard", role: .destructive, action: discard)
                }
            }
            .padding(24).frame(width: 360)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle()).onTapGesture {}
            .accessibilityIdentifier("schedule.workday.discard-confirmation")
            .onAppear { focused = true }
        }
    }
}

/// Native sheet modality protects the parent window. The small bridge handles
/// Escape/Command-W even while the NSTextField field editor is first responder;
/// it never intercepts normal typing, Tab or Return.
private struct WorkdayEditorInteractionBoundary: NSViewRepresentable {
    let message: String?
    let close: () -> Void
    let save: () -> Void
    func makeNSView(context: Context) -> BoundaryView { BoundaryView() }
    func updateNSView(_ view: BoundaryView, context: Context) {
        view.close = close; view.save = save
        if view.message != message {
            view.message = message
            if let message {
                NSAccessibility.post(element: view, notification: .announcementRequested,
                                     userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
            }
        }
    }
    static func dismantleNSView(_ view: BoundaryView, coordinator: ()) { view.stop() }
    final class BoundaryView: NSView {
        var message: String?
        var close: () -> Void = {}
        var save: () -> Void = {}
        private var monitor: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow(); stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window === self.window else { return event }
                if event.keyCode == 53 || (event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "w") {
                    self.close(); return nil
                }
                if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "s" { self.save(); return nil }
                return event
            }
        }
        func stop() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
    }
}
