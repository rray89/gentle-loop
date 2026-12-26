import AppKit
import SwiftUI
import GentleLoopCore

struct ScheduleBlockInspectorView: View {
    @Bindable var editor: ScheduleBlockInspector
    let close: () -> Void
    let saved: () -> Void
    @FocusState private var titleFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Edit block").font(.title2.weight(.semibold))
                        Text(editor.dateLabel).foregroundStyle(.secondary)
                        if editor.endOnly, !editor.isReadOnly {
                            Text("This Focus is in progress. You can change only its end: later, up to the next block, or earlier, but not before now.")
                                .font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("schedule.inspector.end-only")
                        }
                    }
                    field("Title") {
                        TextField(editor.draft.kind == nil ? "" : editor.draft.displayTitle, text: $editor.draft.title)
                            .textFieldStyle(.roundedBorder).controlSize(.large)
                            .focused($titleFocused)
                            .accessibilityIdentifier("schedule.inspector.title")
                            .disabled(editor.endOnly)
                    }
                    field("Type") {
                        HStack(spacing: 0) {
                            typeButton(.focus, title: "Focus", symbol: "briefcase",
                                       color: ScheduleCalendarColor.focusForeground(colorScheme: colorScheme, contrast: contrast))
                            typeButton(.rest, title: "Rest", symbol: "leaf", color: ScheduleCalendarColor.rest)
                        }
                        .disabled(editor.endOnly)
                    }
                    field("Start") { timeField($editor.draft.start, label: "Start").disabled(editor.endOnly) }
                    field("End") {
                        VStack(alignment: .leading, spacing: 12) {
                            ScheduleEndTimeField(input: $editor.draft.end, endsAtDayBoundary: $editor.draft.endsAtDayBoundary,
                                                 dateLabel: editor.dateLabel, followingDateLabel: editor.followingDateLabel,
                                                 error: editor.validationMessage, prefix: "schedule.inspector")
                            HStack {
                                Text("Elapsed duration")
                                Spacer()
                                Text(durationLabel)
                                    .accessibilityIdentifier("schedule.inspector.duration")
                            }
                            .font(.callout).foregroundStyle(.secondary)
                            Text(editor.timeZoneContext)
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("schedule.inspector.time-zone")
                            if let error = editor.validationMessage {
                                Label(error, systemImage: "exclamationmark.circle")
                                    .font(.callout).foregroundStyle(.red)
                                    .accessibilityIdentifier("schedule.inspector.validation")
                            }
                        }
                    }
                    if let error = editor.persistenceError {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.red)
                            .accessibilityIdentifier("schedule.inspector.persistence-error")
                    }
                }
                .padding(24)
                .disabled(editor.isReadOnly)
            }
            Divider()
            HStack(spacing: 10) {
                if editor.canDelete {
                    Button("Delete Block", role: .destructive) { editor.confirmation = .delete }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("schedule.inspector.delete")
                }
                Spacer(minLength: 0)
                Button(editor.isReadOnly ? "Close" : "Cancel", action: close)
                    .accessibilityIdentifier("schedule.inspector.cancel")
                Button("Save", action: saved)
                    .buttonStyle(.borderedProminent).tint(ScheduleCalendarColor.focus)
                    .disabled(!editor.canSave)
                    .accessibilityIdentifier("schedule.inspector.save")
            }
            .controlSize(.large).padding(16)
        }
        .frame(width: 320)
        .accessibilityIdentifier("schedule.inspector")
        .onAppear { if editor.original == nil { titleFocused = true } }
        .onChange(of: editor.draft) { editor.persistenceError = nil }
    }

    private var durationLabel: String {
        guard let minutes = editor.duration, minutes > 0 else { return "—" }
        return minutes >= 60 ? "\(minutes / 60) hr\(minutes % 60 == 0 ? "" : " \(minutes % 60) min")" : "\(minutes) min"
    }
    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            content()
        }
    }
    private func timeField(_ input: Binding<ScheduleClockInput>, label: String) -> some View {
        ScheduleTimeField(input: input, label: label, error: editor.validationMessage, prefix: "schedule.inspector")
    }

    private func typeButton(_ kind: SelectedDayPlanBlockKind, title: String, symbol: String, color: Color) -> some View {
        Button { editor.draft.kind = kind } label: {
            Label(title, systemImage: symbol).frame(maxWidth: .infinity).padding(.vertical, 12)
                .background(editor.draft.kind == kind ? color.opacity(0.10) : .clear)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(editor.draft.kind == kind ? color.opacity(0.5) : .secondary.opacity(0.25)))
        }
        .buttonStyle(.plain).foregroundStyle(editor.draft.kind == kind ? color : .primary)
        .accessibilityAddTraits(editor.draft.kind == kind ? [.isSelected] : [])
        .accessibilityIdentifier("schedule.inspector.type.\(title.lowercased())")
    }
}

struct ScheduleInspectorConfirmation: View {
    let editor: ScheduleBlockInspector
    let keepEditing: () -> Void
    let discard: () -> Void
    let delete: () -> Void
    @FocusState private var keepFocused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.08).contentShape(Rectangle())
                .onTapGesture(perform: keepEditing)
            VStack(alignment: .leading, spacing: 16) {
                Text(editor.confirmation == .delete ? "Delete this block?" : "Discard changes?")
                    .font(.headline)
                Text(editor.confirmation == .delete ? editor.deleteMessage : "Your unsaved changes to this block will be lost.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button(editor.confirmation == .delete ? "Cancel" : "Keep Editing", action: keepEditing)
                        .focused($keepFocused)
                    Button(editor.confirmation == .delete ? "Delete" : "Discard", role: .destructive) {
                        if editor.confirmation == .delete { delete() } else { discard() }
                    }
                }
            }
            .padding(24).frame(width: 360)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle()).onTapGesture {}
            .shadow(radius: 12)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("schedule.inspector.confirmation")
            .onAppear { keepFocused = true }
        }
    }
}

/// NSTextField is used narrowly for the native field editor's arrow commands.
/// SwiftUI owns the value; Return remains a focused-control action, never Save.
struct ScheduleClockTextField: NSViewRepresentable {
    @Binding var input: ScheduleClockInput
    let label: String
    let error: String?
    var prefix = "schedule.inspector"
    @Environment(\.isEnabled) private var isEnabled

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: input.text)
        field.delegate = context.coordinator
        field.font = .monospacedDigitSystemFont(ofSize: 15, weight: .regular)
        field.bezelStyle = .roundedBezel
        field.setAccessibilityIdentifier("\(prefix).\(label.lowercased()).time")
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        field.isEnabled = isEnabled
        if field.stringValue != input.text { field.stringValue = input.text }
        field.setAccessibilityLabel("\(label) time")
        field.setAccessibilityHelp(error)
    }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ScheduleClockTextField
        init(_ parent: ScheduleClockTextField) { self.parent = parent }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.input.text = field.stringValue
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.moveUp(_:)) || commandSelector == #selector(NSResponder.moveDown(_:)) {
                parent.input.step(commandSelector == #selector(NSResponder.moveUp(_:)) ? 5 : -5)
                control.stringValue = parent.input.text
                return true
            }
            return commandSelector == #selector(NSResponder.insertNewline(_:))
        }
    }
}
