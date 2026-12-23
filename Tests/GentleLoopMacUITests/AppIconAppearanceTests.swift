import AppKit
import Foundation
import SwiftUI
import Testing

import GentleLoopCore
import GentleLoopDesign
@testable import GentleLoopMacUI

@Suite("App icon appearance", .serialized)
struct AppIconAppearanceTests {
    private static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    // MARK: Device-local preference

    @Test("A missing or unknown stored shape reads as the Rhythm ring")
    @MainActor
    func preferenceFallsBackToBrandDefault() throws {
        try withIsolatedDefaults { defaults in
            #expect(GentleLoopIconPreference.userDefaults(defaults).style == .rhythmRing)
            defaults.set("retired-shape", forKey: GentleLoopIconPreference.defaultsKey)
            #expect(GentleLoopIconPreference.userDefaults(defaults).style == .rhythmRing)
            // Reading never rewrites what is stored.
            #expect(
                defaults.string(forKey: GentleLoopIconPreference.defaultsKey)
                    == "retired-shape"
            )
        }
    }

    @Test("Intervals persists across a relaunch of the preference")
    @MainActor
    func preferencePersistsAcrossRelaunch() throws {
        try withIsolatedDefaults { defaults in
            let first = GentleLoopIconPreference.userDefaults(defaults)
            first.select(.intervals)
            #expect(first.style == .intervals)
            #expect(
                defaults.string(forKey: GentleLoopIconPreference.defaultsKey)
                    == "intervals"
            )
            #expect(GentleLoopIconPreference.userDefaults(defaults).style == .intervals)
            first.select(.rhythmRing)
            #expect(GentleLoopIconPreference.userDefaults(defaults).style == .rhythmRing)
        }
    }

    @Test("Volatile and default store preferences never write")
    @MainActor
    func volatilePreferenceDoesNotPersist() throws {
        var saves: [String] = []
        let preference = GentleLoopIconPreference(
            load: { nil },
            save: { saves.append($0) },
            remove: {}
        )
        preference.select(.rhythmRing)
        #expect(saves.isEmpty, "Selecting the current shape must not write")
        preference.select(.intervals)
        #expect(saves == ["intervals"])

        let store = try makeStore()
        #expect(store.iconPreference.style == .rhythmRing)
        store.iconPreference.select(.intervals)
        #expect(GentleLoopIconPreference.volatile().style == .rhythmRing)
    }

    @Test("Changing the icon leaves configuration, schedule and session untouched")
    @MainActor
    func iconChangeIsIndependentOfConfiguration() throws {
        let store = try makeStore()
        let configuration = store.configuration
        let session = store.sessionState
        store.iconPreference.select(.intervals)
        store.iconPreference.select(.rhythmRing)
        store.iconPreference.select(.intervals)
        #expect(store.configuration == configuration)
        #expect(store.configuration.revision == configuration.revision)
        #expect(store.sessionState == session)
    }

    // MARK: Running Dock tile

    @Test("Dock tile follows shape and appearance changes until stopped")
    @MainActor
    func dockTileFollowsPreferenceAndAppearance() async throws {
        let preference = GentleLoopIconPreference.volatile()
        var variant = GentleLoopIconVariant.light
        var applied: [GentleLoopDockIconController.Rendition] = []
        var restores = 0
        var appearanceChanged: (@MainActor () -> Void)?
        let controller = GentleLoopDockIconController(
            readStyle: { preference.style },
            readVariant: { variant },
            apply: { applied.append($0) },
            restorePackagedIcon: { restores += 1 },
            observeAppearance: { onChange in
                appearanceChanged = onChange
                return NSObject()
            }
        )
        #expect(applied.isEmpty, "Nothing changes before launch finishes")

        controller.start()
        controller.start()
        #expect(applied == [.init(style: .rhythmRing, variant: .light)])

        preference.select(.intervals)
        await waitUntil { applied.count == 2 }
        #expect(applied.last == .init(style: .intervals, variant: .light))

        // Follow-system and explicit Light/Dark both surface as an
        // effective-appearance change.
        variant = .dark
        appearanceChanged?()
        #expect(applied.last == .init(style: .intervals, variant: .dark))
        appearanceChanged?()
        #expect(applied.count == 3, "Unchanged renditions are not reapplied")

        controller.stop()
        #expect(restores == 1)
        preference.select(.rhythmRing)
        variant = .light
        appearanceChanged?()
        try await Task.sleep(for: .milliseconds(20))
        #expect(applied.count == 3, "A stopped controller ignores changes")

        controller.start()
        #expect(applied.last == .init(style: .rhythmRing, variant: .light))
        controller.stop()
        #expect(restores == 2)
    }

    @Test("Effective appearance maps to the Dock variant")
    @MainActor
    func appearanceVariantMapping() throws {
        let light = try #require(NSAppearance(named: .aqua))
        let dark = try #require(NSAppearance(named: .darkAqua))
        let vibrantDark = try #require(NSAppearance(named: .vibrantDark))
        #expect(GentleLoopIconVariant(appearance: light) == .light)
        #expect(GentleLoopIconVariant(appearance: dark) == .dark)
        #expect(GentleLoopIconVariant(appearance: vibrantDark) == .dark)
    }

    @Test("The running tile keeps activation policy and restores the packaged icon")
    @MainActor
    func liveDockTilePreservesActivationPolicy() async throws {
        let application = NSApplication.shared
        let policy = application.activationPolicy()
        let preference = GentleLoopIconPreference.volatile()
        let controller = GentleLoopDockIconController(preference: preference)
        controller.start()
        defer { controller.stop() }
        let applied = try #require(controller.appliedRendition)
        #expect(applied.style == .rhythmRing)
        #expect(applied.variant == GentleLoopIconVariant(
            appearance: application.effectiveAppearance
        ))
        preference.select(.intervals)
        await waitUntil { controller.appliedRendition?.style == .intervals }
        #expect(application.activationPolicy() == policy)

        for style in GentleLoopIconStyle.allCases {
            for variant in [GentleLoopIconVariant.light, .dark] {
                let image = try #require(
                    GentleLoopAppIconImage.make(style: style, variant: variant)
                )
                #expect(image.size == NSSize(width: 512, height: 512))
                #expect(
                    image.representations.map(\.pixelsWide) == [256, 512, 1_024]
                )
            }
        }
    }

    // MARK: Menu-bar mark

    @Test("Idle ring leaves its single break at the top")
    @MainActor
    func idleRingRendersTopBreak() throws {
        let pixels = try renderStatusMark(style: .rhythmRing, progress: nil)
        #expect(pixels.alpha(x: 9, y: 1.35) < 30, "Top break must be clear")
        #expect(pixels.alpha(x: 9, y: 16.65) > 180)
        #expect(pixels.alpha(x: 1.35, y: 9) > 180)
        #expect(pixels.alpha(x: 16.65, y: 9) > 180)
    }

    @Test("Active ring shows actual progress on its one circle")
    @MainActor
    func activeRingRendersProgressOnSameCircle() throws {
        let edge = 9 - 1.65 / 2
        let pixels = try renderStatusMark(style: .rhythmRing, progress: 0.5)
        // Elapsed half (right) is full strength, remaining half is the track.
        #expect(pixels.alpha(x: 9 + edge, y: 9) > 180)
        let track = pixels.alpha(x: 9 - edge, y: 9)
        #expect(track > 15 && track < 100)
        // Nothing is drawn inside: no idle ring or second circle.
        #expect(pixels.alpha(x: 9, y: 9 - 6.5) < 10)
        #expect(pixels.alpha(x: 9 - 6.5, y: 9) < 10)
        #expect(pixels.alpha(x: 9, y: 9) < 10)
    }

    @Test("Intervals stand alone when idle and sit inside progress when active")
    @MainActor
    func intervalsRenderIdleAndActive() throws {
        let idle = try renderStatusMark(style: .intervals, progress: nil)
        #expect(idle.alpha(x: 6.5, y: 6.4) > 180)
        #expect(idle.alpha(x: 13, y: 11.5) > 180)
        #expect(idle.alpha(x: 9 + 8.4, y: 9) < 10, "Idle bars have no ring")

        let active = try renderStatusMark(style: .intervals, progress: 0.5)
        #expect(active.alpha(x: 9 + 8.4, y: 9) > 150)
        let track = active.alpha(x: 9 - 8.4, y: 9)
        #expect(track > 10 && track < 100)
        #expect(active.alpha(x: 7.2, y: 7.475) > 180)
        #expect(active.alpha(x: 12, y: 11.075) > 180)
    }

    @Test("The menu mark follows the environment's running shape")
    @MainActor
    func statusMarkUsesEnvironmentShape() throws {
        let ring = try renderStatusMark(style: nil, progress: nil)
        #expect(ring.alpha(x: 9, y: 16.65) > 180)
        let bars = try renderStatusMark(
            style: nil,
            progress: nil,
            environmentStyle: .intervals
        )
        #expect(bars.alpha(x: 9, y: 16.65) < 10)
        #expect(bars.alpha(x: 6.5, y: 6.4) > 180)
    }

    // MARK: Product contracts

    @Test("Every icon shape has an English Settings label")
    func iconLabelsAreLocalized() throws {
        let english = Locale(identifier: "en")
        #expect(L10n.string("settings.icon_style", locale: english) == "App icon")
        #expect(
            L10n.string(GentleLoopIconStyle.rhythmRing.titleKey, locale: english)
                == "Rhythm ring"
        )
        #expect(
            L10n.string(GentleLoopIconStyle.intervals.titleKey, locale: english)
                == "Intervals"
        )
        #expect(
            L10n.string("settings.icon_style.detail", locale: english)
                != "settings.icon_style.detail"
        )
    }

    @Test("The bundle names its icon file and stays a regular Dock app")
    func bundleIconMetadata() throws {
        let plist = try propertyList("Apps/GentleLoopMac/Support/Info.plist")
        #expect(plist["CFBundleIconFile"] as? String == "AppIcon")
        #expect(plist["LSUIElement"] == nil)
    }

    @Test("The privacy manifest declares app-only reason CA92.1 for UserDefaults")
    func privacyManifestDeclaresDefaultsAccess() throws {
        let manifest = try propertyList(
            "Apps/GentleLoopMac/Support/PrivacyInfo.xcprivacy"
        )
        let accessed = try #require(
            manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]]
        )
        let defaultsEntry = try #require(
            accessed.first {
                $0["NSPrivacyAccessedAPIType"] as? String
                    == "NSPrivacyAccessedAPICategoryUserDefaults"
            }
        )
        let reasons = try #require(
            defaultsEntry["NSPrivacyAccessedAPITypeReasons"] as? [String]
        )
        #expect(reasons.contains("CA92.1"))
        #expect(manifest["NSPrivacyTracking"] as? Bool == false)
        #expect((manifest["NSPrivacyTrackingDomains"] as? [Any])?.isEmpty == true)
        #expect((manifest["NSPrivacyCollectedDataTypes"] as? [Any])?.isEmpty == true)
    }

    @Test("Ordinary live launches persist the choice; the Debug acceptance root never does")
    @MainActor
    func livePreferenceIsolatesAcceptanceRoot() throws {
        try withIsolatedDefaults { defaults in
            let ordinary = GentleLoopIconPreference.live(
                arguments: ["Gentle Loop"],
                defaults: defaults
            )
            ordinary.select(.intervals)
            #expect(
                defaults.string(forKey: GentleLoopIconPreference.defaultsKey)
                    == "intervals"
            )

            let acceptance = GentleLoopIconPreference.live(
                arguments: [
                    "Gentle Loop",
                    "--gl-history-production-check-root",
                    "/private/tmp/gentle-loop-history-production-check-\(UUID())",
                ],
                defaults: defaults
            )
            #if DEBUG
            // Isolated: starts at the brand default and writes nothing.
            #expect(acceptance.style == .rhythmRing)
            acceptance.select(.rhythmRing)
            acceptance.select(.intervals)
            acceptance.resetToDefault()
            #expect(
                defaults.string(forKey: GentleLoopIconPreference.defaultsKey)
                    == "intervals"
            )
            #else
            // Release ignores the flag and uses the ordinary live store.
            #expect(acceptance.style == .intervals)
            #endif
        }
    }

    @Test("Resetting the preference removes the stored choice and is repeatable")
    @MainActor
    func resetToDefaultIsIdempotent() throws {
        try withIsolatedDefaults { defaults in
            let preference = GentleLoopIconPreference.userDefaults(defaults)
            preference.select(.intervals)
            preference.resetToDefault()
            #expect(preference.style == .rhythmRing)
            #expect(defaults.object(forKey: GentleLoopIconPreference.defaultsKey) == nil)
            preference.resetToDefault()
            #expect(preference.style == .rhythmRing)
            #expect(GentleLoopIconPreference.userDefaults(defaults).style == .rhythmRing)
        }
    }

    // MARK: Main-window header and Settings thumbnails

    @Test(
        "The header mark draws the selected glyph in Focus and Rest colors, filling its frame",
        arguments: GentleLoopIconStyle.allCases
    )
    @MainActor
    func headerMarkUsesBrandColors(style: GentleLoopIconStyle) throws {
        for (scheme, variant) in [
            (ColorScheme.light, GentleLoopIconVariant.light),
            (.dark, .dark),
        ] {
            let palette = GentleLoopIconPalette.dock(variant)
            let pixels = try render(
                GentleLoopBrandMarkView(style: style)
                    .frame(width: 28, height: 28)
                    .environment(\.colorScheme, scheme),
                scale: 4
            )
            #expect(pixels.count { Self.near($0, palette.focus.hex) } > 40)
            #expect(pixels.count { Self.near($0, palette.rest.hex) } > 20)
            // Legible: the glyph's own bounds span the header frame.
            let opaqueColumns = (0..<pixels.width).filter { column in
                (0..<pixels.height).contains {
                    pixels.rgba(column: column, row: $0).a > 128
                }
            }
            #expect((opaqueColumns.first ?? .max) <= 3)
            #expect((opaqueColumns.last ?? 0) >= pixels.width - 4)
        }
    }

    @Test("The header follows the live choice without waiting for the minute timer")
    @MainActor
    func headerFollowsPreferenceImmediately() async throws {
        let preference = GentleLoopIconPreference.volatile()
        let probe = IconStyleProbe()
        let host = NSHostingView(
            rootView: HeaderStyleHost(preference: preference, probe: probe)
        )
        host.frame = NSRect(x: 0, y: 0, width: 28, height: 28)
        let window = NSWindow(
            contentRect: host.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        await waitUntil {
            host.layoutSubtreeIfNeeded()
            return probe.seen.last == .rhythmRing
        }

        preference.select(.intervals)
        await waitUntil {
            host.layoutSubtreeIfNeeded()
            return probe.seen.last == .intervals
        }
        #expect(probe.seen.last == .intervals)
    }

    @Test("Only the current icon thumbnail carries the blue selection outline")
    @MainActor
    func thumbnailSelectionOutline() throws {
        let preference = GentleLoopIconPreference.volatile()
        let side = GentleLoopIconStyleThumbnailButton.artworkSide
            + 2 * GentleLoopIconStyleThumbnailButton.inset
        let isBlue: (Pixel) -> Bool = {
            $0.a > 150 && $0.b > 180 && $0.r < 90 && $0.g < 175
        }
        for selected in GentleLoopIconStyle.allCases {
            preference.select(selected)
            let pixels = try render(
                GentleLoopIconStylePicker(preference: preference)
                    .environment(\.colorScheme, .light),
                scale: 2
            )
            // Between the left badge (which extends past its outline) and
            // the right thumbnail's leading edge.
            let split = Int(
                (side + GentleLoopIconStylePicker.spacing - 2) * 2
            )
            let leftBlue = pixels.count(columns: 0..<split, where: isBlue)
            let rightBlue = pixels.count(
                columns: split..<pixels.width,
                where: isBlue
            )
            if selected == GentleLoopIconStyle.allCases[0] {
                #expect(leftBlue > 100 && rightBlue == 0)
            } else {
                #expect(rightBlue > 100 && leftBlue == 0)
            }
        }
    }

    @Test("Each icon thumbnail has its own stable accessibility identifier")
    func thumbnailAccessibilityIdentifiers() {
        let identifiers = GentleLoopIconStyle.allCases.map(
            AccessibilityID.settingsIconStyleOption
        )
        #expect(Set(identifiers).count == GentleLoopIconStyle.allCases.count)
        #expect(!identifiers.contains(AccessibilityID.settingsIconStyle))
    }

    // MARK: Helpers

    private static func near(_ pixel: Pixel, _ hex: UInt32) -> Bool {
        pixel.a > 240
            && abs(pixel.r - Int((hex >> 16) & 0xFF)) <= 4
            && abs(pixel.g - Int((hex >> 8) & 0xFF)) <= 4
            && abs(pixel.b - Int(hex & 0xFF)) <= 4
    }

    @MainActor
    private func render(
        _ content: some View,
        scale: CGFloat
    ) throws -> MarkPixels {
        let renderer = ImageRenderer(content: content)
        renderer.scale = scale
        let image = try #require(renderer.cgImage)
        return try MarkPixels(image, scale: scale)
    }

    @MainActor
    private func withIsolatedDefaults(
        _ body: (UserDefaults) throws -> Void
    ) throws {
        let suite = "com.gentleloop.tests.icon-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    @MainActor
    private func renderStatusMark(
        style: GentleLoopIconStyle?,
        progress: Double?,
        environmentStyle: GentleLoopIconStyle = .brandDefault
    ) throws -> MarkPixels {
        let scale: CGFloat = 8
        let renderer = ImageRenderer(
            content: GentleLoopStatusMarkView(style: style, progress: progress)
                .environment(\.gentleLoopIconStyle, environmentStyle)
                .environment(\.colorScheme, .light)
        )
        renderer.scale = scale
        let image = try #require(renderer.cgImage)
        return try MarkPixels(image, scale: scale)
    }

    @MainActor
    private func makeStore() throws -> GentleLoopAppStore {
        let now = Date(timeIntervalSince1970: 1_788_800_000)
        let timeZone = TimeZone(secondsFromGMT: 0)!
        let reading = ClockReading(
            wallTime: now,
            continuousTime: .init(scopeID: UUID(), seconds: 100)
        )
        return GentleLoopAppStore(
            sessionState: SessionState(
                activeIntent: nil, automation: .running,
                completedIntents: [], routineCompletedFocusCount: 0,
                commandResultsByID: [:]
            ),
            timeline: try TodayTimelineSeedFactory.empty(at: now, timeZone: timeZone),
            timeZone: timeZone,
            clock: { reading },
            configuration: .fresh(makeID: UUID.init),
            makeID: UUID.init
        )
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<1_000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("Timed out waiting for icon propagation")
    }

    private func propertyList(_ path: String) throws -> [String: Any] {
        let data = try Data(
            contentsOf: Self.repositoryRoot.appending(path: path)
        )
        return try #require(
            PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any]
        )
    }
}

/// Alpha readback of an 18 × 18 pt render, addressed in points (y down).
private struct MarkPixels {
    let width: Int
    let height: Int
    let scale: CGFloat
    let bytes: [UInt8]

    init(_ image: CGImage, scale: CGFloat) throws {
        width = image.width
        height = image.height
        self.scale = scale
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(
                image,
                in: CGRect(x: 0, y: 0, width: image.width, height: image.height)
            )
            return true
        }
        try #require(drawn)
        bytes = buffer
    }

    func alpha(x: CGFloat, y: CGFloat) -> Int {
        let column = min(max(Int(x * scale), 0), width - 1)
        let row = min(max(Int(y * scale), 0), height - 1)
        return Int(bytes[(row * width + column) * 4 + 3])
    }

    /// Straight (un-premultiplied) color at a pixel, rows from the top.
    func rgba(column: Int, row: Int) -> Pixel {
        let offset = (row * width + column) * 4
        let a = Int(bytes[offset + 3])
        func straight(_ value: UInt8) -> Int {
            a == 0 ? 0 : min(255, Int(value) * 255 / a)
        }
        return Pixel(
            r: straight(bytes[offset]),
            g: straight(bytes[offset + 1]),
            b: straight(bytes[offset + 2]),
            a: a
        )
    }

    func count(
        columns: Range<Int>? = nil,
        where predicate: (Pixel) -> Bool
    ) -> Int {
        let range = columns.map {
            max($0.lowerBound, 0)..<min($0.upperBound, width)
        } ?? 0..<width
        var total = 0
        for row in 0..<height {
            for column in range where predicate(rgba(column: column, row: row)) {
                total += 1
            }
        }
        return total
    }
}

private struct Pixel {
    let r: Int, g: Int, b: Int, a: Int
}

/// Records the icon shape a main-window subview actually receives.
@MainActor
private final class IconStyleProbe {
    var seen: [GentleLoopIconStyle] = []
}

/// Mirrors the app's main-window composition: the preference is read in the
/// scene body, outside a long periodic timeline.
private struct HeaderStyleHost: View {
    let preference: GentleLoopIconPreference
    let probe: IconStyleProbe

    var body: some View {
        TimelineView(.periodic(from: .now, by: 3_600)) { _ in
            HeaderStyleProbeView(probe: probe)
        }
        .gentleLoopIconStyle(from: preference)
    }
}

private struct HeaderStyleProbeView: View {
    let probe: IconStyleProbe
    @Environment(\.gentleLoopIconStyle) private var style

    var body: some View {
        let _ = probe.seen.append(style)
        GentleLoopBrandMarkView()
    }
}
