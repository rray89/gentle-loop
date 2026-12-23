#if DEBUG
import AppKit
import SwiftUI
import XCTest

@testable import GentleLoopMacUI

/// Exercises the actual SwiftUI preview through AppKit's responder and
/// key-equivalent entry points. All windows stay unordered and all data is
/// temporary; this suite does not activate or attach to the user's app.
/// Responder-only checks deliberately bypass shortcut arbitration. Arbitration
/// checks try performKeyEquivalent first and dispatch keyDown only if unhandled.
@MainActor
final class M3RestPresentationLabKeyboardRoutingTests: XCTestCase {
    func testSecondEscapeCancelsTheMountedConfirmation() async throws {
        let fixture = try MountedA12KeyboardHost()
        defer { fixture.close() }
        try await fixture.settle()
        let executionID = fixture.session.currentExecutionID

        fixture.escapeKey()
        try await fixture.settle()
        XCTAssertTrue(fixture.escape.showsConfirmationCard, "One responder Escape should open the card and keep it open")

        fixture.escapeKey()
        try await fixture.settle()
        XCTAssertFalse(fixture.escape.showsConfirmationCard, "A second responder Escape should cancel the card")
        XCTAssertEqual(fixture.session.currentExecutionID, executionID)
        XCTAssertEqual(fixture.session.mode, .offScreen)
        XCTAssertFalse(fixture.window.isVisible)
    }

    func testExternalFocusDoesNotCancelThePreviewOrMoveFocus() async throws {
        let fixture = try MountedA12KeyboardHost()
        defer { fixture.close() }
        try await fixture.settle()
        fixture.escapeKey()
        try await fixture.settle()
        XCTAssertTrue(fixture.escape.showsConfirmationCard)

        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.externalField))
        try await fixture.settle()
        let externalResponder = try XCTUnwrap(fixture.window.firstResponder)
        XCTAssertNotNil(fixture.externalField.currentEditor())

        fixture.escapeKey(checkKeyEquivalent: true)
        try await fixture.settle()
        XCTAssertTrue(fixture.escape.showsConfirmationCard, "Escape from an external Lab control must not cancel A12")
        XCTAssertTrue(fixture.window.firstResponder === externalResponder, "A12 must not reclaim external keyboard focus")
    }

    func testKeyEquivalentArbitrationThenResponderDispatchTogglesOncePerEvent() async throws {
        let fixture = try MountedA12KeyboardHost()
        defer { fixture.close() }
        try await fixture.settle()
        for _ in 0..<3 {
            XCTAssertFalse(fixture.escapeKey(checkKeyEquivalent: true))
            try await fixture.settle()
            XCTAssertTrue(fixture.escape.showsConfirmationCard, "One event must leave the card open")
            XCTAssertFalse(fixture.escapeKey(checkKeyEquivalent: true))
            try await fixture.settle()
            XCTAssertFalse(fixture.escape.showsConfirmationCard, "One cancellation event must leave the card closed")
        }
    }

    func testExternalFocusDoesNotOpenTheClosedCard() async throws {
        let fixture = try MountedA12KeyboardHost()
        defer { fixture.close() }
        try await fixture.settle()
        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.externalField))
        try await fixture.settle()
        let externalResponder = try XCTUnwrap(fixture.window.firstResponder)
        fixture.escapeKey(checkKeyEquivalent: true)
        try await fixture.settle()
        XCTAssertTrue(fixture.window.firstResponder === externalResponder)
        XCTAssertFalse(fixture.escape.showsConfirmationCard)
    }

    func testOtherCancelShortcutKeepsItsExternalOwner() async throws {
        let fixture = try MountedA12KeyboardHost(includeOtherCancelShortcut: true)
        defer { fixture.close() }
        try await fixture.settle()
        fixture.escapeKey()
        try await fixture.settle()
        XCTAssertTrue(fixture.escape.showsConfirmationCard)
        fixture.escapeKey()
        try await fixture.settle()
        XCTAssertFalse(fixture.escape.showsConfirmationCard)
        XCTAssertEqual(fixture.events.otherCancelCount, 0)
        fixture.escapeKey()
        try await fixture.settle()
        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.externalField))
        try await fixture.settle()
        let externalResponder = try XCTUnwrap(fixture.window.firstResponder)
        XCTAssertTrue(fixture.escapeKey(checkKeyEquivalent: true))
        try await fixture.settle()
        XCTAssertEqual(fixture.events.otherCancelCount, 1)
        XCTAssertTrue(fixture.escape.showsConfirmationCard)
        XCTAssertTrue(fixture.window.firstResponder === externalResponder)
    }

    func testNativeWindowAndDefaultCardCancelShortcutRemainFunctional() async throws {
        _ = NSApplication.shared
        let session = try M3RestPresentationLabSession.open(.scheduledRest)
        defer { session.close() }
        let state = try XCTUnwrap(session.breakViewState)
        let escape = BreakPresentationEscapeSession()
        escape.update(isControlDisplay: true)
        var windowEscapeCount = 0
        let window = SystemBreakPresentationWindow(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 900, height: 500),
            makeContent: { _ in
                AnyView(BreakPresentationView(
                    state: state,
                    showsPrimaryControls: true,
                    send: { _ in XCTFail("Native Escape must not send a Rest action") },
                    dismissPresentation: {},
                    escapeSession: escape
                ))
            },
            onEmergencyEscape: {
                windowEscapeCount += 1
                escape.handleEscape()
            }
        )
        defer { window.closeAndRelease() }
        window.update(frame: window.frame, isControlDisplay: true)
        let key = MountedA12KeyboardHost.keyEvent(window: window, type: .keyDown, keyCode: 53, characters: "\u{1b}")
        window.keyDown(with: key)
        try await Task.sleep(for: .milliseconds(150))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(escape.showsConfirmationCard)
        XCTAssertTrue(try XCTUnwrap(window.contentView).performKeyEquivalent(with: key))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(escape.showsConfirmationCard)
        XCTAssertEqual(windowEscapeCount, 1)
        window.keyDown(with: key)
        XCTAssertTrue(escape.showsConfirmationCard)
        window.keyDown(with: key)
        XCTAssertFalse(escape.showsConfirmationCard)
        XCTAssertEqual(windowEscapeCount, 3)
        XCTAssertFalse(window.isVisible)
    }
}

@MainActor
private final class MountedA12KeyboardHost {
    let session: M3RestPresentationLabSession
    let escape: BreakPresentationEscapeSession
    let externalField: NSTextField
    let events: KeyboardHostEvents
    let host: EscapeTraceHostingView<AnyView>
    let window: NSWindow

    init(includeOtherCancelShortcut: Bool = false) throws {
        _ = NSApplication.shared
        let session = try M3RestPresentationLabSession.open(.scheduledRest)
        let escape = BreakPresentationEscapeSession()
        escape.update(isControlDisplay: true)
        self.session = session
        self.escape = escape
        let field = NSTextField(string: "External Lab control")
        externalField = field
        let events = KeyboardHostEvents()
        self.events = events
        let preview = M3RestPresentationLabLivePreview(
            session: session,
            escapeSession: escape,
            isFixtureVisible: true,
            onAction: { _ in XCTFail("Escape must not send a Rest action") },
            onSwitchToOnScreen: { session.showOnScreenRest() },
            onShowBreakScreen: { session.showBreakScreen() },
            onExtendRest: { _ in XCTFail("Escape must not extend Rest") },
            onFocusNow: { XCTFail("Escape must not start Focus") }
        )
        host = EscapeTraceHostingView(rootView: AnyView(
            VStack {
                if includeOtherCancelShortcut {
                    Button("Other Lab Cancel") { events.otherCancelCount += 1 }
                        .keyboardShortcut(.cancelAction)
                }
                ExternalKeyboardField(field: field)
                    .frame(height: 28)
                preview
            }
        ))
        host.frame = CGRect(x: 0, y: 0, width: 900, height: 550)
        window = NSWindow(
            contentRect: host.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeFirstResponder(host)
        host.layoutSubtreeIfNeeded()
    }

    func settle() async throws {
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        let responderType = window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        print("A12 EVENT card=\(escape.showsConfirmationCard) visible=\(window.isVisible) responder=\(responderType)")
    }

    @discardableResult
    func escapeKey(checkKeyEquivalent: Bool = false) -> Bool {
        let down = Self.keyEvent(window: window, type: .keyDown, keyCode: 53, characters: "\u{1b}")
        let handled = checkKeyEquivalent && host.performKeyEquivalent(with: down)
        if !handled {
            window.firstResponder?.keyDown(with: down)
        }
        window.firstResponder?.keyUp(with: Self.keyEvent(window: window, type: .keyUp, keyCode: 53, characters: "\u{1b}"))
        return handled
    }

    static func keyEvent(window: NSWindow, type: NSEvent.EventType, keyCode: UInt16, characters: String) -> NSEvent {
        NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )!
    }

    func close() {
        window.contentView = nil
        window.close()
        session.close()
    }
}

@MainActor
private final class KeyboardHostEvents {
    var otherCancelCount = 0
}

private struct ExternalKeyboardField: NSViewRepresentable {
    let field: NSTextField

    func makeNSView(context: Context) -> NSTextField { field }
    func updateNSView(_ nsView: NSTextField, context: Context) {}
}

@MainActor
private final class EscapeTraceHostingView<Content: View>: NSHostingView<Content> {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let handled = super.performKeyEquivalent(with: event)
        print("A12 EVENT host.performKeyEquivalent key=\(event.keyCode) handled=\(handled)")
        return handled
    }

    override func keyDown(with event: NSEvent) {
        print("A12 EVENT host.keyDown key=\(event.keyCode)")
        super.keyDown(with: event)
    }
}
#endif
