import AppKit
import CoreGraphics
import GentleLoopCore
import Foundation
import Testing

@testable import GentleLoopMacUI

@Suite("A13 trigger-time display ownership")
@MainActor
struct A13DisplayOwnershipTests {
    @Test("Pointer on a secondary display owns controls before activation")
    func pointerOnSecondaryAtEntry() throws {
        let rig = A13CoordinatorRig()
        rig.pointerLocation = CGPoint(x: 1_200, y: 300)
        rig.frontmostID = 1
        rig.coordinator.present(phaseID: UUID())
        #expect(rig.controlIDs == [2])
        #expect(rig.evidenceCount == 1)
        let sampleIndex = try #require(rig.events.firstIndex(of: "evidence"))
        let activationIndex = try #require(rig.events.firstIndex(of: "activate"))
        #expect(sampleIndex < activationIndex)
        #expect(rig.focus.captureCount == 1)
        #expect(rig.focus.activationCount == 1)
        #expect(rig.maximumOwners == 1)
    }

    @Test("Missing, outside, or non-finite pointer falls through to an eligible frontmost window",
          arguments: [nil, CGPoint(x: -500, y: -500), CGPoint(x: CGFloat.nan, y: 300)])
    func frontmostFallback(pointer: CGPoint?) {
        let rig = A13CoordinatorRig()
        rig.pointerLocation = pointer
        rig.frontmostID = 2
        rig.coordinator.present(phaseID: UUID())
        #expect(rig.controlIDs == [2])
    }

    @Test("Unavailable or removed frontmost evidence falls through to macOS primary",
          arguments: [UInt32?.none, UInt32(999)])
    func primaryFallback(frontmostID: UInt32?) {
        let rig = A13CoordinatorRig()
        rig.displays.reverse() // Enumeration order must not stand in for primary.
        rig.frontmostID = frontmostID
        rig.coordinator.present(phaseID: UUID())
        #expect(rig.controlIDs == [1])
    }

    @Test("Selection evidence cannot widen main-display-only coverage")
    func selectionHonorsCoveragePreference() {
        let rig = A13CoordinatorRig()
        rig.displays = BreakPresentationDisplayCatalog.select(rig.displays, for: .mainDisplay)
        rig.pointerLocation = CGPoint(x: 1_200, y: 300)
        rig.frontmostID = 2
        rig.coordinator.present(phaseID: UUID())
        #expect(rig.openWindows.map(\.displayID) == [1])
        #expect(rig.controlIDs == [1])
    }

    @Test("No primary still has one deterministic owner; no screens has none")
    func deterministicLastFallbackAndEmptyEntry() {
        let rig = A13CoordinatorRig()
        rig.displays = [Self.display(3, x: -1_000), Self.display(2, x: 1_000)]
        rig.coordinator.present(phaseID: UUID())
        #expect(rig.controlIDs == [3])
        rig.coordinator.dismiss(restoreFocus: false)
        rig.displays = []
        rig.coordinator.present(phaseID: UUID())
        #expect(rig.openWindows.isEmpty)
        #expect(rig.coordinator.presentedPhaseID == nil)
        #expect(rig.unavailableCount == 1)
        #expect(rig.focus.activationCount == 1)
        #expect(rig.evidenceCount == 1)
        #expect(BreakPresentationControlDisplaySelection.select(from: [], evidence: .unavailable) == nil)
    }

    @Test("Pointer movement, refresh, frame changes, and added screens cannot steal a surviving owner")
    func survivingOwnerIsFrozen() {
        let rig = A13CoordinatorRig()
        let phaseID = UUID()
        rig.pointerLocation = CGPoint(x: 1_200, y: 300)
        rig.coordinator.present(phaseID: phaseID)
        let owner = rig.window(2)
        owner.escapeSession.handleEscape()
        rig.pointerLocation = CGPoint(x: 300, y: 300)
        rig.frontmostID = 1
        rig.coordinator.present(phaseID: phaseID)
        rig.displays = [Self.display(1, x: 0), Self.display(2, x: 1_000), Self.display(3, x: 2_000, primary: true)]
        rig.coordinator.reconcile()
        rig.displays[1] = Self.display(2, x: 1_500)
        rig.coordinator.reconcile()
        #expect(rig.controlIDs == [2])
        #expect(rig.evidenceCount == 1)
        #expect(rig.window(2) === owner)
        #expect(owner.frame.minX == 1_500)
        #expect(owner.escapeSession.showsConfirmationCard)
        #expect(rig.openWindows.count == 3)
        #expect(rig.focus.activationCount == 1)
    }

    @Test("Lost owner is demoted and its card cleared before pointer-selected successor is promoted")
    func ownerLossTransfersSingleEscapeOwnership() throws {
        let rig = A13CoordinatorRig()
        let phaseID = UUID()
        rig.pointerLocation = CGPoint(x: 1_200, y: 300)
        rig.coordinator.present(phaseID: phaseID)
        rig.broadcastEscape()
        let oldOwner = rig.window(2)
        #expect(oldOwner.escapeSession.showsConfirmationCard)
        #expect(rig.openWindows.filter { $0.escapeSession.showsConfirmationCard }.count == 1)
        rig.events.removeAll()
        rig.displays = [Self.display(1, x: 0, primary: true), Self.display(3, x: 2_000)]
        rig.pointerLocation = CGPoint(x: 2_200, y: 300)
        rig.coordinator.reconcile()
        #expect(rig.controlIDs == [3])
        #expect(rig.evidenceCount == 2)
        #expect(!oldOwner.escapeSession.showsConfirmationCard)
        #expect(!oldOwner.escapeSession.isControlDisplay)
        #expect(oldOwner.isClosed)
        let demoteIndex = try #require(rig.events.firstIndex(of: "relinquish:2"))
        let promoteIndex = try #require(rig.events.firstIndex(of: "promote:3"))
        let closeIndex = try #require(rig.events.firstIndex(of: "close:2"))
        #expect(demoteIndex < promoteIndex)
        #expect(promoteIndex < closeIndex)
        #expect(rig.maximumOwners == 1)
        #expect(rig.coordinator.presentedPhaseID == phaseID)
        #expect(rig.focus.captureCount == 1)
        #expect(rig.focus.restoreCount == 0)
        #expect(!rig.window(3).escapeSession.showsConfirmationCard)
        rig.broadcastEscape(includingClosed: true)
        #expect(rig.windows.filter { $0.escapeSession.showsConfirmationCard }.map(\.displayID) == [3])
        rig.broadcastEscape(includingClosed: true)
        #expect(rig.windows.allSatisfy { !$0.escapeSession.showsConfirmationCard })
    }

    @Test("Owner removal resamples frontmost when pointer is unavailable")
    func ownerLossUsesFreshFallback() {
        let rig = A13CoordinatorRig()
        rig.pointerLocation = CGPoint(x: 300, y: 300)
        rig.coordinator.present(phaseID: UUID())
        rig.displays = [Self.display(2, x: 1_000), Self.display(3, x: 2_000, primary: true)]
        rig.pointerLocation = nil
        rig.frontmostID = 2
        rig.coordinator.reconcile()
        #expect(rig.controlIDs == [2])
        #expect(rig.evidenceCount == 2)
    }

    @Test("Mirrors and duplicate IDs still produce one logical window and one Esc card per owner")
    func mirroredCatalogAndDuplicateInput() {
        let rig = A13CoordinatorRig()
        let primary = Self.display(1, x: 0, primary: true)
        let second = Self.display(2, x: 1_000)
        rig.displays = BreakPresentationDisplayCatalog.logicalDisplays(from: [
            .init(id: 1, frame: primary.frame, isPrimary: true, mirrorsDisplayID: nil),
            .init(id: 7, frame: primary.frame, isPrimary: false, mirrorsDisplayID: 1),
            .init(id: 2, frame: second.frame, isPrimary: false, mirrorsDisplayID: nil),
            .init(id: 2, frame: second.frame, isPrimary: false, mirrorsDisplayID: nil),
        ]) + [second]
        rig.pointerLocation = CGPoint(x: 300, y: 300)
        rig.coordinator.present(phaseID: UUID())
        rig.broadcastEscape()
        #expect(rig.openWindows.map(\.displayID) == [1, 2])
        #expect(rig.controlIDs == [1])
        #expect(rig.openWindows.filter { $0.escapeSession.showsConfirmationCard }.count == 1)
    }

    @Test("A new Rest identity selects afresh and discards the prior card; same identity never resamples")
    func newRestIdentityReselects() {
        let rig = A13CoordinatorRig()
        rig.pointerLocation = CGPoint(x: 1_200, y: 300)
        let firstID = UUID()
        rig.coordinator.present(phaseID: firstID)
        let oldOwner = rig.window(2)
        oldOwner.escapeSession.handleEscape()
        rig.pointerLocation = CGPoint(x: 300, y: 300)
        rig.coordinator.present(phaseID: firstID)
        #expect(rig.controlIDs == [2])
        let nextID = UUID()
        rig.coordinator.present(phaseID: nextID)
        #expect(rig.controlIDs == [1])
        #expect(rig.evidenceCount == 2)
        #expect(rig.coordinator.presentedPhaseID == nextID)
        #expect(oldOwner.isClosed)
        #expect(!oldOwner.escapeSession.showsConfirmationCard)
        #expect(rig.focus.captureCount == 2)
        #expect(rig.focus.activationCount == 2)
        #expect(rig.focus.restoreCount == 0)
        #expect(rig.maximumOwners == 1)
    }

    @Test("Zero screens clears the card and dismisses once without focus restoration")
    func zeroScreensDuringRest() {
        let rig = A13CoordinatorRig()
        rig.coordinator.present(phaseID: UUID())
        rig.broadcastEscape()
        rig.displays = []
        rig.coordinator.reconcile()
        rig.coordinator.reconcile()
        #expect(rig.windows.allSatisfy { $0.isClosed && !$0.escapeSession.showsConfirmationCard })
        #expect(rig.unavailableCount == 1)
        #expect(rig.focus.restoreCount == 0)
        #expect(rig.evidenceCount == 1)
        #expect(rig.coordinator.presentedPhaseID == nil)
    }

    @Test("Injected display-change notifications drive real coordinator hotplug without polling")
    func monitorDisplayChangeEvent() throws {
        let now = Date(timeIntervalSince1970: 50_000)
        let reading = ClockReading(wallTime: now, continuousTime: .init(scopeID: UUID(), seconds: 500))
        let store = GentleLoopAppStore(
            sessionState: .init(activeIntent: nil, automation: .running, completedIntents: [],
                                routineCompletedFocusCount: 0, commandResultsByID: [:]),
            timeline: try TodayTimeline(axisStart: now.addingTimeInterval(-60), axisEnd: now.addingTimeInterval(3_600),
                                        observationBoundary: now, observedCoverage: .complete, segments: [
                                            .init(id: "active", lane: .observed, category: .activeUse,
                                                  start: now.addingTimeInterval(-60), end: now, disposition: .elapsed)
                                        ]),
            timeZone: TimeZone(secondsFromGMT: 0)!, clock: { reading },
            configuration: GentleLoopConfiguration.fresh { UUID() }, makeID: UUID.init
        )
        let rig = A13CoordinatorRig()
        let center = NotificationCenter()
        let monitor = SystemBreakPresentationMonitor(
            store: store, coordinator: rig.coordinator,
            workspaceCenter: NotificationCenter(), systemCenter: center,
            distributedCenter: NotificationCenter(), soundPlayer: A13SilentSound()
        )
        defer { monitor.stop() }
        rig.pointerLocation = CGPoint(x: 1_200, y: 300)
        rig.coordinator.present(phaseID: UUID())
        rig.displays.append(Self.display(3, x: 2_000))
        center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        #expect(rig.openWindows.count == 3)
        #expect(rig.controlIDs == [2])
        #expect(rig.evidenceCount == 1)
        rig.displays.removeAll { $0.id == 2 }
        rig.pointerLocation = CGPoint(x: 2_200, y: 300)
        center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        #expect(rig.controlIDs == [3])
        #expect(rig.evidenceCount == 2)
        #expect(rig.window(2).isClosed)
    }

    private static func display(_ id: UInt32, x: CGFloat, primary: Bool = false) -> BreakPresentationDisplay {
        .init(id: id, frame: CGRect(x: x, y: 0, width: 1_000, height: 700), isPrimary: primary)
    }
}

@MainActor
private final class A13CoordinatorRig {
    var displays = [
        BreakPresentationDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1_000, height: 700), isPrimary: true),
        BreakPresentationDisplay(id: 2, frame: CGRect(x: 1_000, y: 0, width: 1_000, height: 700), isPrimary: false),
    ]
    var pointerLocation: CGPoint?
    var frontmostID: UInt32?
    var events: [String] = []
    var evidenceCount = 0
    var unavailableCount = 0
    var maximumOwners = 0
    private(set) var windows: [A13RecordingWindow] = []
    lazy var focus = A13RecordingFocus { [unowned self] in events.append($0) }
    lazy var coordinator = BreakPresentationWindowCoordinator(
        displays: { [unowned self] in displays },
        selectionEvidence: { [unowned self] in
            events.append("evidence")
            evidenceCount += 1
            return .init(pointerLocation: pointerLocation, frontmostWindowDisplayID: frontmostID)
        },
        makeWindow: { [unowned self] display in
            let window = A13RecordingWindow(displayID: display.id) { [unowned self] event in
                events.append(event)
                maximumOwners = max(maximumOwners, controlIDs.count)
            }
            windows.append(window)
            return window
        },
        focusManager: focus,
        onPresentationUnavailable: { [unowned self] in unavailableCount += 1 }
    )
    var openWindows: [A13RecordingWindow] { windows.filter { !$0.isClosed } }
    var controlIDs: [UInt32] { openWindows.filter(\.isControlDisplay).map(\.displayID) }
    func window(_ id: UInt32) -> A13RecordingWindow { windows.last { $0.displayID == id }! }
    func broadcastEscape(includingClosed: Bool = false) {
        for window in includingClosed ? windows : openWindows { window.escapeSession.handleEscape() }
    }
}

@MainActor
private final class A13RecordingWindow: BreakPresentationWindowManaging {
    let displayID: UInt32
    let escapeSession = BreakPresentationEscapeSession()
    let record: (String) -> Void
    var frame = CGRect.zero
    var isControlDisplay = false
    var isClosed = false
    init(displayID: UInt32, record: @escaping (String) -> Void) { self.displayID = displayID; self.record = record }
    func update(frame: CGRect, isControlDisplay: Bool) {
        self.frame = frame
        self.isControlDisplay = isControlDisplay
        escapeSession.update(isControlDisplay: isControlDisplay)
        record("\(isControlDisplay ? "promote" : "secondary"):\(displayID)")
    }
    func orderFront(makeKey: Bool) { record("show:\(displayID):\(makeKey)") }
    func relinquishControl() {
        isControlDisplay = false
        escapeSession.update(isControlDisplay: false)
        record("relinquish:\(displayID)")
    }
    func closeAndRelease() { isClosed = true; record("close:\(displayID)") }
}

@MainActor
private final class A13RecordingFocus: BreakPresentationFocusManaging {
    let record: (String) -> Void
    var captureCount = 0
    var activationCount = 0
    var restoreCount = 0
    init(record: @escaping (String) -> Void) { self.record = record }
    func capturePriorApplication() { captureCount += 1; record("capture") }
    func activatePresentation() { activationCount += 1; record("activate") }
    func restorePriorApplicationIfAppropriate() { restoreCount += 1; record("restore") }
}

@MainActor
private final class A13SilentSound: BreakPresentationSoundPlaying {
    func playOpeningSound() {}
}
