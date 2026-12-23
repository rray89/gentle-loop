import Observation

/// One owner for the editor and a requested departure. App navigation calls
/// this boundary regardless of whether a button was pressed by mouse, keyboard
/// or accessibility; native focus and activation need no event interception.
@MainActor @Observable
final class ScheduleInspectorSession {
    var editor: ScheduleBlockInspector?
    var workdayEditor: FutureWorkdayEditor?
    @ObservationIgnored private var pendingDeparture: (() -> Void)?

    func requestDeparture(_ perform: @escaping () -> Void) {
        if let workdayEditor {
            if workdayEditor.showsDiscard { keepEditing(); return }
            if workdayEditor.isDirty { pendingDeparture = perform; workdayEditor.showsDiscard = true }
            else { finishEditing(); perform() }
            return
        }
        guard let editor else { perform(); return }
        guard editor.confirmation == nil else { keepEditing(); return }
        if editor.isDirty {
            pendingDeparture = perform
            editor.confirmation = .discard
        } else {
            finishEditing()
            perform()
        }
    }

    func requestClose() -> Bool {
        pendingDeparture = nil
        if let workdayEditor {
            guard workdayEditor.requestClose() else { return false }
            finishEditing(); return true
        }
        guard let editor else { return true }
        guard editor.requestClose() else { return false }
        finishEditing()
        return true
    }

    func keepEditing() {
        pendingDeparture = nil
        editor?.confirmation = nil
        workdayEditor?.showsDiscard = false
    }

    func discard() {
        guard editor?.confirmation == .discard || workdayEditor?.showsDiscard == true else { return }
        let departure = pendingDeparture
        finishEditing()
        departure?()
    }

    func finishEditing() {
        pendingDeparture = nil
        editor = nil
        workdayEditor = nil
    }
}
