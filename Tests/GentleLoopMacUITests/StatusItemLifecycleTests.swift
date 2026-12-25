import AppKit
import Foundation
import Testing

@testable import GentleLoopMacUI

@Suite("Persistent status-item lifecycle contract")
struct StatusItemLifecycleTests {

    private static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    @Test("The app owns exactly one native status-item surface")
    func appUsesOneNativeStatusItemController() throws {
        let appSource = try String(
            contentsOf: Self.repositoryRoot.appending(
                path: "Apps/GentleLoopMac/App/GentleLoopApp.swift"
            ),
            encoding: .utf8
        )

        #expect(
            !appSource.contains("MenuBarExtra"),
            "The managed SwiftUI scene can be hidden behind Control Center."
        )
        #expect(
            appSource.components(
                separatedBy: "PersistentStatusItemController("
            ).count - 1 == 1,
            "The app must create one native status-item owner."
        )
        #expect(appSource.contains("LiveMenuBarStatusLabel("))
        #expect(appSource.contains(
            "MenuBarStatusLabel(state: store.status())"
        ))
        #expect(appSource.contains("StatusMenuContent("))
    }

    @Test("The native host owns creation, popover, and removal")
    func nativeHostOwnsTheWholeSurface() throws {
        let controllerSource = try String(
            contentsOf: Self.repositoryRoot.appending(
                path: "Apps/GentleLoopMac/Sources/GentleLoopMacUI/Support/PersistentStatusItemController.swift"
            ),
            encoding: .utf8
        )

        #expect(controllerSource.contains(
            "NSStatusBar.system.statusItem("
        ))
        #expect(controllerSource.contains(
            "NSStatusBar.system.removeStatusItem("
        ))
        #expect(controllerSource.contains("NSPopover()"))
        #expect(controllerSource.contains("PassThroughHostingView"))
    }

    @Test("Installation is idempotent until removal")
    func installationGateIsIdempotent() {
        var gate = StatusItemInstallationGate()

        let firstInstallation = gate.beginInstallation()
        let duplicateInstallation = gate.beginInstallation()
        #expect(firstInstallation)
        #expect(!duplicateInstallation)

        gate.didRemoveItem()
        let installationAfterRemoval = gate.beginInstallation()
        #expect(installationAfterRemoval)
    }

    @Test("An open popover closes on a click in another app, then stops watching")
    @MainActor
    func outsideClickClosesThePopover() {
        var installed: [@MainActor (NSPoint) -> Void] = []
        var removed = 0
        var closes = 0
        var dismissal = PopoverOutsideClickDismissal(
            install: { onClick in installed.append(onClick); return installed.count },
            remove: { _ in removed += 1 }
        )

        let statusItem = NSRect(x: 900, y: 1050, width: 60, height: 30)
        let onItem: @MainActor (NSPoint) -> Bool = { point in
            PopoverOutsideClickDismissal.isOnStatusItem(point, buttonWindowFrame: statusItem)
        }
        dismissal.popoverDidShow(isOnStatusItem: onItem, close: { closes += 1 })
        dismissal.popoverDidShow(isOnStatusItem: onItem, close: { closes += 1 })
        #expect(installed.count == 1, "One monitor per open popover.")
        #expect(dismissal.isWatching)

        installed[0](NSPoint(x: 930, y: 1065))
        installed[0](NSPoint(x: 930, y: 1080))
        #expect(closes == 0, "The status button's own click, top edge included, is its toggle.")

        installed[0](NSPoint(x: 960, y: 1065))
        installed[0](NSPoint(x: 930, y: 1050))
        installed[0](NSPoint(x: 930, y: 1049.5))
        installed[0](NSPoint(x: 400, y: 500))
        #expect(closes == 4, "The next item, the area below the menu bar and elsewhere are outside.")

        dismissal.popoverDidClose()
        dismissal.popoverDidClose()
        #expect(removed == 1, "Closing removes the monitor once.")
        #expect(!dismissal.isWatching)

        dismissal.popoverDidShow(isOnStatusItem: { _ in false }, close: { closes += 1 })
        #expect(installed.count == 2, "Reopening watches again.")
    }

    @Test("The live popover watches outside clicks and stops on every close")
    func livePopoverUsesOutsideClickDismissal() throws {
        let controllerSource = try String(
            contentsOf: Self.repositoryRoot.appending(
                path: "Apps/GentleLoopMac/Sources/GentleLoopMacUI/Support/PersistentStatusItemController.swift"
            ),
            encoding: .utf8
        )
        #expect(controllerSource.contains("addGlobalMonitorForEvents"))
        #expect(controllerSource.contains("popover.delegate = self"))
        #expect(controllerSource.contains("guard popover.isShown else { return }"))
        #expect(controllerSource.contains("func popoverDidClose(_ notification: Notification)"))
    }

    @Test("The popover takes the app's appearance each time it opens")
    func popoverFollowsTheAppAppearance() throws {
        let source = try String(
            contentsOf: Self.repositoryRoot.appending(
                path: "Apps/GentleLoopMac/Sources/GentleLoopMacUI/Support/PersistentStatusItemController.swift"
            ),
            encoding: .utf8
        )
        let adopts = try #require(source.range(
            of: "popover.appearance = NSApplication.shared.appearance"
        ))
        let shows = try #require(source.range(of: "popover.show("))
        #expect(adopts.lowerBound < shows.lowerBound)
    }

    @Test("Status labels size the native item to their intrinsic content")
    func statusLabelsUseIntrinsicWidth() throws {
        let appSource = try String(
            contentsOf: Self.repositoryRoot.appending(
                path: "Apps/GentleLoopMac/App/GentleLoopApp.swift"
            ),
            encoding: .utf8
        )

        let controllerSource = try String(
            contentsOf: Self.repositoryRoot.appending(
                path: "Apps/GentleLoopMac/Sources/GentleLoopMacUI/Support/PersistentStatusItemController.swift"
            ),
            encoding: .utf8
        )

        #expect(!appSource.contains("itemLength: 94"))
        #expect(!appSource.contains(".frame(width: 86"))
        #expect(controllerSource.contains(
            "withLength: NSStatusItem.variableLength"
        ))
        #expect(controllerSource.contains("fittingWidthDidChange"))
    }
}
