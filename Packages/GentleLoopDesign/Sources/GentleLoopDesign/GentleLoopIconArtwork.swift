import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The approved Daylight icon shapes. Rhythm ring is the brand default and
/// the only shape packaged for Finder; Intervals is an optional runtime shape.
public enum GentleLoopIconStyle: String, CaseIterable, Sendable {
    case rhythmRing
    case intervals

    public static let brandDefault: GentleLoopIconStyle = .rhythmRing

    /// Missing or unknown stored values fall back to the brand default.
    public init(storedValue: String?) {
        self = storedValue.flatMap(Self.init(rawValue:)) ?? .brandDefault
    }
}

/// Dock tile appearance. The menu-bar mark is monochrome and has no variant.
public enum GentleLoopIconVariant: Sendable, Equatable {
    case light
    case dark
}

/// One drawable part of an icon, expressed in the approved board's y-down
/// design space (100 × 100 for the Dock tile, 18 × 18 for the menu mark).
public struct GentleLoopIconElement: Sendable, Equatable {
    public enum Ink: Sendable, Equatable {
        /// Full-strength menu foreground.
        case foreground
        /// Menu progress track: the foreground at 20% opacity.
        case track
        case focus
        case rest
    }

    public enum Shape: Sendable, Equatable {
        /// A round-capped arc. Angles are degrees in y-down space, so -90 is
        /// twelve o'clock and increasing angles run visually clockwise.
        case arc(
            center: CGPoint,
            radius: CGFloat,
            startDegrees: CGFloat,
            endDegrees: CGFloat,
            lineWidth: CGFloat
        )
        /// A filled capsule whose corner radius is half its height.
        case capsule(CGRect)
    }

    public let shape: Shape
    public let ink: Ink

    public init(shape: Shape, ink: Ink) {
        self.shape = shape
        self.ink = ink
    }

    /// A fill-ready outline, so every renderer paints the same geometry.
    public var outline: CGPath {
        switch shape {
        case let .arc(center, radius, startDegrees, endDegrees, lineWidth):
            let path = CGMutablePath()
            path.addArc(
                center: center,
                radius: radius,
                startAngle: startDegrees * .pi / 180,
                endAngle: endDegrees * .pi / 180,
                clockwise: false
            )
            return path.copy(
                strokingWithWidth: lineWidth,
                lineCap: .round,
                lineJoin: .round,
                miterLimit: 10
            )
        case let .capsule(rect):
            let radius = rect.height / 2
            return CGPath(
                roundedRect: rect,
                cornerWidth: radius,
                cornerHeight: radius,
                transform: nil
            )
        }
    }
}

/// Exact geometry of the approved Daylight icons, in y-down design units.
/// Dock tile (100 × 100): a superellipse (exponent 0.47) inset to 1...99.
/// Rhythm ring: three repeats, 120° apart, of a focus arc from -79° to -17°
/// and a rest arc from 5° to 19°, radius 31, width 8.5, round caps, around
/// (50, 50). Intervals: a focus capsule at (12.8, 34, 58 × 15) and a rest
/// capsule at (61.3, 53.3, 25.5 × 15). Menu mark (18 × 18): idle ring of
/// radius 7.65 and width 1.8 from -62° to 242° (one break at the top); idle
/// bars at (1, 5, 11 × 2.8) and (10, 10.1, 6.1 × 2.8). An active mark draws
/// a 20% track and the actual progress clockwise from -90° on one outer
/// circle (ring width 1.65; bars width 1.2, with smaller bars at
/// (3, 6.4, 8.4 × 2.15) and (9.8, 10, 4.5 × 2.15) inside).
public enum GentleLoopIconGeometry {
    /// Side of the Dock tile design space.
    public static let dockDesignSize: CGFloat = 100
    /// Side of the monochrome menu-bar mark, in points.
    public static let statusMarkSize: CGFloat = 18

    /// The tile's superellipse, inset one unit inside the design space.
    public static var dockTileShape: CGPath {
        squircle(in: CGRect(x: 1, y: 1, width: 98, height: 98))
    }

    public static func dockGlyph(
        _ style: GentleLoopIconStyle
    ) -> [GentleLoopIconElement] {
        switch style {
        case .intervals:
            return [
                GentleLoopIconElement(
                    shape: .capsule(
                        CGRect(x: 12.8, y: 34, width: 58, height: 15)
                    ),
                    ink: .focus
                ),
                GentleLoopIconElement(
                    shape: .capsule(
                        CGRect(x: 61.3, y: 53.3, width: 25.5, height: 15)
                    ),
                    ink: .rest
                ),
            ]
        case .rhythmRing:
            let center = CGPoint(x: 50, y: 50)
            return [CGFloat(0), 120, 240].flatMap { offset in
                [
                    GentleLoopIconElement(
                        shape: .arc(
                            center: center,
                            radius: 31,
                            startDegrees: -79 + offset,
                            endDegrees: -17 + offset,
                            lineWidth: 8.5
                        ),
                        ink: .focus
                    ),
                    GentleLoopIconElement(
                        shape: .arc(
                            center: center,
                            radius: 31,
                            startDegrees: 5 + offset,
                            endDegrees: 19 + offset,
                            lineWidth: 8.5
                        ),
                        ink: .rest
                    ),
                ]
            }
        }
    }

    /// The menu-bar mark. `progress == nil` is the idle mark; any value is
    /// the actual elapsed fraction of the live phase, drawn clockwise from
    /// twelve o'clock on the one outer circle.
    public static func statusMark(
        _ style: GentleLoopIconStyle,
        progress: Double?
    ) -> [GentleLoopIconElement] {
        let center = CGPoint(x: 9, y: 9)
        guard let progress else {
            switch style {
            case .rhythmRing:
                // One break, centered at twelve o'clock.
                return [
                    GentleLoopIconElement(
                        shape: .arc(
                            center: center,
                            radius: 7.65,
                            startDegrees: -62,
                            endDegrees: 242,
                            lineWidth: 1.8
                        ),
                        ink: .foreground
                    ),
                ]
            case .intervals:
                return [
                    GentleLoopIconElement(
                        shape: .capsule(
                            CGRect(x: 1.0, y: 5.0, width: 11.0, height: 2.8)
                        ),
                        ink: .foreground
                    ),
                    GentleLoopIconElement(
                        shape: .capsule(
                            CGRect(x: 10.0, y: 10.1, width: 6.1, height: 2.8)
                        ),
                        ink: .foreground
                    ),
                ]
            }
        }

        let lineWidth: CGFloat = style == .rhythmRing ? 1.65 : 1.2
        let radius = 9 - lineWidth / 2
        var elements = [
            GentleLoopIconElement(
                shape: .arc(
                    center: center,
                    radius: radius,
                    startDegrees: 0,
                    endDegrees: 360,
                    lineWidth: lineWidth
                ),
                ink: .track
            ),
        ]
        let fraction = progress.isFinite ? min(max(progress, 0), 1) : 0
        if fraction > 0 {
            elements.append(
                GentleLoopIconElement(
                    shape: .arc(
                        center: center,
                        radius: radius,
                        startDegrees: -90,
                        endDegrees: -90 + 360 * CGFloat(fraction),
                        lineWidth: lineWidth
                    ),
                    ink: .foreground
                )
            )
        }
        if style == .intervals {
            elements += [
                GentleLoopIconElement(
                    shape: .capsule(
                        CGRect(x: 3, y: 6.4, width: 8.4, height: 2.15)
                    ),
                    ink: .foreground
                ),
                GentleLoopIconElement(
                    shape: .capsule(
                        CGRect(x: 9.8, y: 10.0, width: 4.5, height: 2.15)
                    ),
                    ink: .foreground
                ),
            ]
        }
        return elements
    }

    static func squircle(in rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        for index in 0..<240 {
            let angle = CGFloat(index) * 2 * .pi / 240
            let cosine = cos(angle)
            let sine = sin(angle)
            let x = rect.midX + rect.width / 2
                * (cosine >= 0 ? 1 : -1) * pow(abs(cosine), 0.47)
            let y = rect.midY + rect.height / 2
                * (sine >= 0 ? 1 : -1) * pow(abs(sine), 0.47)
            if index == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        path.closeSubpath()
        return path
    }
}

/// sRGB colors from the approved board.
public struct GentleLoopIconPalette: Sendable, Equatable {
    public struct RGBA: Sendable, Equatable {
        public let hex: UInt32
        public let alpha: CGFloat

        public init(_ hex: UInt32, alpha: CGFloat = 1) {
            self.hex = hex
            self.alpha = alpha
        }

        public var cgColor: CGColor {
            CGColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: alpha
            )
        }
    }

    public let focus: RGBA
    public let rest: RGBA
    public let ground: RGBA
    public let gradientStart: RGBA
    public let gradientEnd: RGBA
    public let outline: RGBA
    public let shadow: RGBA

    public static func dock(_ variant: GentleLoopIconVariant) -> Self {
        switch variant {
        case .light:
            Self(
                focus: RGBA(0x8569B8),
                rest: RGBA(0xC77C55),
                ground: RGBA(0xFBF7F0),
                gradientStart: RGBA(0xFFFDFA),
                gradientEnd: RGBA(0xF0EAE2),
                outline: RGBA(0x7A6B61, alpha: 0.22),
                shadow: RGBA(0x17121A, alpha: 0.18)
            )
        case .dark:
            Self(
                focus: RGBA(0xB6A0DE),
                rest: RGBA(0xD99B77),
                ground: RGBA(0x302E35),
                gradientStart: RGBA(0x403D45),
                gradientEnd: RGBA(0x29282E),
                outline: RGBA(0xFFFFFF, alpha: 0.15),
                shadow: RGBA(0x17121A, alpha: 0.18)
            )
        }
    }
}

public enum GentleLoopIconRenderingError: Error, Equatable {
    case contextUnavailable
    case encodingFailed
    case invalidDestination(String)
    case destinationExists(String)
}

/// Deterministic CoreGraphics rendering shared by the running Dock tile and
/// the packaged application icon.
public enum GentleLoopIconRenderer {
    /// macOS icon grid: the tile occupies 824 of 1,024 canvas pixels.
    public static let tileFraction: CGFloat = 824.0 / 1024.0
    /// Pixels per design unit on the approved board (72 pt at 2×).
    static let boardPixelsPerUnit: CGFloat = 1.44

    /// The tile's 100-unit design space inside a square canvas, in y-down
    /// canvas pixels.
    public static func tileFrame(canvasPixels: Int) -> CGRect {
        let side = CGFloat(canvasPixels) * tileFraction
        let inset = (CGFloat(canvasPixels) - side) / 2
        return CGRect(x: inset, y: inset, width: side, height: side)
    }

    public static func dockImage(
        style: GentleLoopIconStyle,
        variant: GentleLoopIconVariant,
        pixelSize: Int
    ) throws -> CGImage {
        guard
            pixelSize > 0,
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil,
                width: pixelSize,
                height: pixelSize,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else {
            throw GentleLoopIconRenderingError.contextUnavailable
        }
        context.clear(
            CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize)
        )
        let frame = tileFrame(canvasPixels: pixelSize)
        let unit = frame.width / GentleLoopIconGeometry.dockDesignSize
        // Match the board: a y-down design space.
        context.translateBy(x: 0, y: CGFloat(pixelSize))
        context.scaleBy(x: 1, y: -1)
        context.translateBy(x: frame.minX, y: frame.minY)
        context.scaleBy(x: unit, y: unit)
        drawDockTile(
            style: style,
            variant: variant,
            in: context,
            colorSpace: colorSpace,
            shadowScale: unit / boardPixelsPerUnit
        )
        guard let image = context.makeImage() else {
            throw GentleLoopIconRenderingError.contextUnavailable
        }
        return image
    }

    /// Draws the tile in the current y-down 100-unit space. Shadow offset
    /// and blur are device-space values, so `shadowScale` keeps them
    /// proportional to the board at any size.
    static func drawDockTile(
        style: GentleLoopIconStyle,
        variant: GentleLoopIconVariant,
        in context: CGContext,
        colorSpace: CGColorSpace,
        shadowScale: CGFloat
    ) {
        let palette = GentleLoopIconPalette.dock(variant)
        let shape = GentleLoopIconGeometry.dockTileShape

        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: -1.5 * shadowScale),
            blur: 3 * shadowScale,
            color: palette.shadow.cgColor
        )
        context.addPath(shape)
        context.setFillColor(palette.ground.cgColor)
        context.fillPath()
        context.restoreGState()

        context.saveGState()
        context.addPath(shape)
        context.clip()
        if let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                palette.gradientStart.cgColor,
                palette.gradientEnd.cgColor,
            ] as CFArray,
            locations: [0, 1]
        ) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: 30, y: 0),
                end: CGPoint(x: 66, y: 100),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        context.restoreGState()

        context.addPath(shape)
        context.setLineWidth(0.72)
        context.setStrokeColor(palette.outline.cgColor)
        context.strokePath()

        for element in GentleLoopIconGeometry.dockGlyph(style) {
            context.addPath(element.outline)
            context.setFillColor(
                element.ink == .rest
                    ? palette.rest.cgColor
                    : palette.focus.cgColor
            )
            context.fillPath()
        }
    }

    public static func pngData(
        _ image: CGImage,
        dotsPerInch: Int = 72
    ) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw GentleLoopIconRenderingError.encodingFailed
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [
                kCGImagePropertyDPIWidth: dotsPerInch,
                kCGImagePropertyDPIHeight: dotsPerInch,
            ] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw GentleLoopIconRenderingError.encodingFailed
        }
        return data as Data
    }
}

/// The packaged Finder/Dock-at-rest icon: always the light Rhythm ring.
public enum GentleLoopAppIconSet {
    public struct Entry: Sendable, Equatable {
        public let filename: String
        public let pixelSize: Int
        public let isRetina: Bool
    }

    public static let packagedStyle: GentleLoopIconStyle = .brandDefault
    public static let packagedVariant: GentleLoopIconVariant = .light

    /// The complete `iconutil` iconset, each size rendered natively.
    public static let entries: [Entry] = [16, 32, 128, 256, 512].flatMap {
        points in
        [
            Entry(
                filename: "icon_\(points)x\(points).png",
                pixelSize: points,
                isRetina: false
            ),
            Entry(
                filename: "icon_\(points)x\(points)@2x.png",
                pixelSize: points * 2,
                isRetina: true
            ),
        ]
    }

    public static func pngData(for entry: Entry) throws -> Data {
        try GentleLoopIconRenderer.pngData(
            GentleLoopIconRenderer.dockImage(
                style: packagedStyle,
                variant: packagedVariant,
                pixelSize: entry.pixelSize
            ),
            dotsPerInch: entry.isRetina ? 144 : 72
        )
    }

    /// Writes a new `.iconset` directory. The destination must not exist:
    /// nothing already on disk is ever replaced or removed, and the caller
    /// owns (and cleans) the workspace that contains it.
    public static func write(to directory: URL) throws {
        guard directory.pathExtension == "iconset" else {
            throw GentleLoopIconRenderingError.invalidDestination(
                directory.path
            )
        }
        let fileManager = FileManager.default
        let existing = (try? directory.checkResourceIsReachable()) == true
            || (try? fileManager.destinationOfSymbolicLink(
                atPath: directory.path
            )) != nil
        guard !existing else {
            throw GentleLoopIconRenderingError.destinationExists(
                directory.path
            )
        }
        try fileManager.createDirectory(
            at: directory.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // Non-intermediate creation fails instead of adopting a directory
        // that appeared after the check above.
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: false
        )
        for entry in entries {
            try pngData(for: entry).write(
                to: directory.appending(path: entry.filename),
                options: .atomic
            )
        }
    }
}
