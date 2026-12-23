import AppKit
import Observation
import OSLog

import GentleLoopDesign

extension GentleLoopIconVariant {
    /// Follows the app's effective appearance, which is the explicit Light or
    /// Dark preference when set and the system appearance under System.
    init(appearance: NSAppearance) {
        self = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? .dark
            : .light
    }
}

/// Builds the running Dock tile from the shared Daylight artwork.
@MainActor
public enum GentleLoopAppIconImage {
    private static let pointSize: CGFloat = 512
    private static let pixelSizes = [256, 512, 1_024]
    private static var cache: [String: NSImage] = [:]

    public static func make(
        style: GentleLoopIconStyle,
        variant: GentleLoopIconVariant
    ) -> NSImage? {
        let key = "\(style.rawValue).\(variant)"
        if let cached = cache[key] {
            return cached
        }
        let image = NSImage(
            size: NSSize(width: pointSize, height: pointSize)
        )
        for pixels in pixelSizes {
            guard let rendered = try? GentleLoopIconRenderer.dockImage(
                style: style,
                variant: variant,
                pixelSize: pixels
            ) else {
                continue
            }
            let representation = NSBitmapImageRep(cgImage: rendered)
            representation.size = image.size
            image.addRepresentation(representation)
        }
        guard !image.representations.isEmpty else {
            return nil
        }
        cache[key] = image
        return image
    }
}

/// Keeps the running app's Dock tile on the chosen shape and the current
/// appearance. It only swaps the tile image: activation policy, Dock
/// visibility and windows are untouched, and nothing is written to the
/// bundle or Launch Services. Stopping restores the packaged icon.
@MainActor
public final class GentleLoopDockIconController {
    public struct Rendition: Equatable, Sendable {
        public let style: GentleLoopIconStyle
        public let variant: GentleLoopIconVariant
    }

    private static let logger = Logger(
        subsystem: "com.gentleloop.mac",
        category: "dock-icon"
    )

    private let readStyle: () -> GentleLoopIconStyle
    private let readVariant: () -> GentleLoopIconVariant
    private let apply: (Rendition) -> Void
    private let restorePackagedIcon: () -> Void
    private let observeAppearance:
        (@escaping @MainActor () -> Void) -> AnyObject?

    private var isRunning = false
    private var generation: UInt = 0
    private var appearanceObservation: AnyObject?
    private(set) var appliedRendition: Rendition?

    public convenience init(preference: GentleLoopIconPreference) {
        self.init(
            readStyle: { preference.style },
            readVariant: {
                GentleLoopIconVariant(
                    appearance: NSApplication.shared.effectiveAppearance
                )
            },
            apply: { rendition in
                guard let image = GentleLoopAppIconImage.make(
                    style: rendition.style,
                    variant: rendition.variant
                ) else {
                    GentleLoopDockIconController.logger.error(
                        "Could not render the Dock icon"
                    )
                    return
                }
                NSApplication.shared.applicationIconImage = image
            },
            restorePackagedIcon: {
                NSApplication.shared.applicationIconImage = nil
            },
            observeAppearance: { onChange in
                NSApplication.shared.observe(
                    \.effectiveAppearance,
                    options: [.new]
                ) { @Sendable _, _ in
                    Task { @MainActor in
                        onChange()
                    }
                }
            }
        )
    }

    init(
        readStyle: @escaping () -> GentleLoopIconStyle,
        readVariant: @escaping () -> GentleLoopIconVariant,
        apply: @escaping (Rendition) -> Void,
        restorePackagedIcon: @escaping () -> Void,
        observeAppearance:
            @escaping (@escaping @MainActor () -> Void) -> AnyObject?
    ) {
        self.readStyle = readStyle
        self.readVariant = readVariant
        self.apply = apply
        self.restorePackagedIcon = restorePackagedIcon
        self.observeAppearance = observeAppearance
    }

    public func start() {
        guard !isRunning else {
            return
        }
        isRunning = true
        generation &+= 1
        let current = generation
        appearanceObservation = observeAppearance { [weak self] in
            guard let self, self.isRunning, self.generation == current else {
                return
            }
            self.refresh()
        }
        observeStyle(generation: current)
    }

    /// Restores the packaged Rhythm ring, e.g. while the app quits.
    public func stop() {
        guard isRunning else {
            return
        }
        isRunning = false
        generation &+= 1
        appearanceObservation = nil
        appliedRendition = nil
        restorePackagedIcon()
    }

    private func observeStyle(generation current: UInt) {
        guard isRunning, generation == current else {
            return
        }
        withObservationTracking {
            _ = readStyle()
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observeStyle(generation: current)
            }
        }
        refresh()
    }

    private func refresh() {
        let rendition = Rendition(style: readStyle(), variant: readVariant())
        guard rendition != appliedRendition else {
            return
        }
        appliedRendition = rendition
        apply(rendition)
    }
}
