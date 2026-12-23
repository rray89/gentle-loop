import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import GentleLoopDesign

@Suite("Daylight icon artwork")
struct GentleLoopIconArtworkTests {
    // MARK: Style defaults

    @Test("Rhythm ring is the brand default and the fallback for unknown values")
    func brandDefaultAndFallback() {
        #expect(GentleLoopIconStyle.brandDefault == .rhythmRing)
        #expect(GentleLoopIconStyle(storedValue: nil) == .rhythmRing)
        #expect(GentleLoopIconStyle(storedValue: "") == .rhythmRing)
        #expect(GentleLoopIconStyle(storedValue: "squiggle") == .rhythmRing)
        #expect(GentleLoopIconStyle(storedValue: "intervals") == .intervals)
        #expect(GentleLoopIconStyle(storedValue: "rhythmRing") == .rhythmRing)
        #expect(GentleLoopIconStyle.allCases == [.rhythmRing, .intervals])
    }

    // MARK: Dock geometry

    @Test("The Dock ring is three focus/rest pairs on the board's circle")
    func dockRingGeometry() {
        let glyph = GentleLoopIconGeometry.dockGlyph(.rhythmRing)
        #expect(glyph.count == 6)
        var expected: [GentleLoopIconElement] = []
        for offset in [CGFloat(0), 120, 240] {
            expected.append(.init(
                shape: .arc(
                    center: CGPoint(x: 50, y: 50), radius: 31,
                    startDegrees: -79 + offset, endDegrees: -17 + offset,
                    lineWidth: 8.5
                ),
                ink: .focus
            ))
            expected.append(.init(
                shape: .arc(
                    center: CGPoint(x: 50, y: 50), radius: 31,
                    startDegrees: 5 + offset, endDegrees: 19 + offset,
                    lineWidth: 8.5
                ),
                ink: .rest
            ))
        }
        #expect(glyph == expected)
    }

    @Test("The Dock intervals are the board's two offset capsules")
    func dockIntervalsGeometry() {
        #expect(GentleLoopIconGeometry.dockGlyph(.intervals) == [
            .init(
                shape: .capsule(CGRect(x: 12.8, y: 34, width: 58, height: 15)),
                ink: .focus
            ),
            .init(
                shape: .capsule(
                    CGRect(x: 61.3, y: 53.3, width: 25.5, height: 15)
                ),
                ink: .rest
            ),
        ])
    }

    @Test("Board palette colors are exact for both appearances")
    func paletteColors() {
        let light = GentleLoopIconPalette.dock(.light)
        #expect(light.focus.hex == 0x8569B8)
        #expect(light.rest.hex == 0xC77C55)
        #expect(light.ground.hex == 0xFBF7F0)
        #expect(light.gradientStart.hex == 0xFFFDFA)
        #expect(light.gradientEnd.hex == 0xF0EAE2)
        #expect(light.outline == .init(0x7A6B61, alpha: 0.22))
        let dark = GentleLoopIconPalette.dock(.dark)
        #expect(dark.focus.hex == 0xB6A0DE)
        #expect(dark.rest.hex == 0xD99B77)
        #expect(dark.ground.hex == 0x302E35)
        #expect(dark.gradientStart.hex == 0x403D45)
        #expect(dark.gradientEnd.hex == 0x29282E)
        #expect(dark.outline == .init(0xFFFFFF, alpha: 0.15))
    }

    // MARK: Menu-bar geometry

    @Test("The idle menu ring has exactly one break, centered at twelve o'clock")
    func idleRingHasOneTopBreak() throws {
        let mark = GentleLoopIconGeometry.statusMark(.rhythmRing, progress: nil)
        try #require(mark.count == 1)
        guard case let .arc(center, radius, start, end, width) = mark[0].shape
        else {
            Issue.record("Idle ring must be one arc")
            return
        }
        #expect(center == CGPoint(x: 9, y: 9))
        #expect(radius == 7.65)
        #expect(width == 1.8)
        #expect(mark[0].ink == .foreground)
        let gap = 360 - (end - start)
        #expect(gap == 56)
        #expect((end - 360 + start) / 2 == -90)
    }

    @Test(
        "Active ring draws actual progress on the same single circle",
        arguments: [0.25, 0.5, 0.9]
    )
    func activeRingUsesOneCircle(progress: Double) throws {
        let mark = GentleLoopIconGeometry.statusMark(
            .rhythmRing,
            progress: progress
        )
        try #require(mark.count == 2)
        let arcs = mark.compactMap { element -> (CGPoint, CGFloat, CGFloat, CGFloat)? in
            guard case let .arc(center, radius, start, end, _) = element.shape
            else { return nil }
            return (center, radius, start, end)
        }
        try #require(arcs.count == 2)
        #expect(arcs[0].0 == arcs[1].0)
        #expect(arcs[0].1 == arcs[1].1)
        #expect(arcs[0].1 == 9 - 1.65 / 2)
        #expect(mark[0].ink == .track)
        #expect(arcs[0].2 == 0 && arcs[0].3 == 360)
        #expect(mark[1].ink == .foreground)
        #expect(arcs[1].2 == -90)
        #expect(abs(arcs[1].3 - (-90 + 360 * CGFloat(progress))) < 0.0001)
    }

    @Test("Active intervals sit inside the actual progress circle")
    func activeIntervalsSitInsideProgress() throws {
        let mark = GentleLoopIconGeometry.statusMark(.intervals, progress: 0.5)
        try #require(mark.count == 4)
        guard case let .arc(center, radius, _, _, width) = mark[0].shape else {
            Issue.record("Active intervals need a progress track")
            return
        }
        #expect(width == 1.2)
        #expect(radius == 8.4)
        guard case let .arc(_, _, start, end, _) = mark[1].shape else {
            Issue.record("Active intervals need a progress arc")
            return
        }
        #expect(start == -90 && end == 90)
        let capsules = mark.compactMap { element -> CGRect? in
            guard case let .capsule(rect) = element.shape else { return nil }
            return rect
        }
        #expect(capsules == [
            CGRect(x: 3, y: 6.4, width: 8.4, height: 2.15),
            CGRect(x: 9.8, y: 10.0, width: 4.5, height: 2.15),
        ])
        let innerEdge = radius - width / 2
        for rect in capsules {
            for corner in [
                CGPoint(x: rect.minX, y: rect.minY),
                CGPoint(x: rect.maxX, y: rect.minY),
                CGPoint(x: rect.minX, y: rect.maxY),
                CGPoint(x: rect.maxX, y: rect.maxY),
            ] {
                #expect(hypot(corner.x - center.x, corner.y - center.y) < innerEdge)
            }
        }
    }

    @Test("Idle intervals stand alone without any circle")
    func idleIntervalsStandAlone() {
        let mark = GentleLoopIconGeometry.statusMark(.intervals, progress: nil)
        #expect(mark == [
            .init(
                shape: .capsule(CGRect(x: 1.0, y: 5.0, width: 11.0, height: 2.8)),
                ink: .foreground
            ),
            .init(
                shape: .capsule(CGRect(x: 10.0, y: 10.1, width: 6.1, height: 2.8)),
                ink: .foreground
            ),
        ])
    }

    @Test("Progress is clamped; zero or invalid progress draws only the track")
    func progressClamping() {
        for style in GentleLoopIconStyle.allCases {
            for empty in [0.0, -1, .nan] {
                let mark = GentleLoopIconGeometry.statusMark(style, progress: empty)
                #expect(mark.filter { $0.ink == .track }.count == 1)
                #expect(!mark.contains {
                    if case .arc = $0.shape { return $0.ink == .foreground }
                    return false
                })
            }
            let full = GentleLoopIconGeometry.statusMark(style, progress: 4)
            guard case let .arc(_, _, start, end, _) = full[1].shape else {
                Issue.record("Full progress must draw an arc")
                continue
            }
            #expect(start == -90 && end == 270)
        }
    }

    // MARK: Rendering

    @Test("Light ring renders the board colors on a warm white tile")
    func lightRingPixels() throws {
        let image = try GentleLoopIconRenderer.dockImage(
            style: .rhythmRing, variant: .light, pixelSize: 1_024
        )
        #expect(image.width == 1_024 && image.height == 1_024)
        let pixels = try PixelBuffer(image)
        expect(pixels.at(design: polar(-48)), matches: 0x8569B8)
        expect(pixels.at(design: polar(12)), matches: 0xC77C55)
        expect(pixels.at(design: polar(132)), matches: 0xC77C55)
        let ground = pixels.at(design: CGPoint(x: 50, y: 50))
        #expect(ground.a == 255)
        #expect(ground.r >= 0xF0 && ground.g >= 0xEA && ground.b >= 0xE2)
        #expect(pixels.at(x: 2, y: 2).a == 0)
    }

    @Test("Dark ring uses charcoal with the brighter purple and apricot")
    func darkRingPixels() throws {
        let image = try GentleLoopIconRenderer.dockImage(
            style: .rhythmRing, variant: .dark, pixelSize: 1_024
        )
        let pixels = try PixelBuffer(image)
        expect(pixels.at(design: polar(-48)), matches: 0xB6A0DE)
        expect(pixels.at(design: polar(12)), matches: 0xD99B77)
        let ground = pixels.at(design: CGPoint(x: 50, y: 50))
        #expect(ground.r <= 0x40 && ground.g <= 0x3D && ground.b <= 0x45)
        #expect(ground.r >= 0x29)
    }

    @Test("Intervals renders its focus and rest capsules")
    func intervalsPixels() throws {
        let image = try GentleLoopIconRenderer.dockImage(
            style: .intervals, variant: .light, pixelSize: 512
        )
        let pixels = try PixelBuffer(image)
        expect(pixels.at(design: CGPoint(x: 41.8, y: 41.5)), matches: 0x8569B8)
        expect(pixels.at(design: CGPoint(x: 74.05, y: 60.8)), matches: 0xC77C55)
    }

    // MARK: Packaged icon

    @Test("The packaged iconset covers every size with the light ring")
    func packagedIconsetEntries() throws {
        #expect(GentleLoopAppIconSet.packagedStyle == .rhythmRing)
        #expect(GentleLoopAppIconSet.packagedVariant == .light)
        #expect(GentleLoopAppIconSet.entries.map(\.filename) == [
            "icon_16x16.png", "icon_16x16@2x.png",
            "icon_32x32.png", "icon_32x32@2x.png",
            "icon_128x128.png", "icon_128x128@2x.png",
            "icon_256x256.png", "icon_256x256@2x.png",
            "icon_512x512.png", "icon_512x512@2x.png",
        ])
        #expect(GentleLoopAppIconSet.entries.map(\.pixelSize) == [
            16, 32, 32, 64, 128, 256, 256, 512, 512, 1_024,
        ])
    }

    @Test("Iconset generation is deterministic and natively sized")
    func iconsetGenerationIsDeterministic() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "gentle-loop-iconset-\(UUID().uuidString)"
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appending(path: "first/AppIcon.iconset")
        let second = root.appending(path: "second/AppIcon.iconset")
        try GentleLoopAppIconSet.write(to: first)
        try GentleLoopAppIconSet.write(to: second)

        let names = try FileManager.default
            .contentsOfDirectory(atPath: first.path).sorted()
        #expect(names == GentleLoopAppIconSet.entries.map(\.filename).sorted())
        for entry in GentleLoopAppIconSet.entries {
            let a = try Data(contentsOf: first.appending(path: entry.filename))
            let b = try Data(contentsOf: second.appending(path: entry.filename))
            #expect(a == b, "\(entry.filename) is not deterministic")
            let source = try #require(CGImageSourceCreateWithData(a as CFData, nil))
            let decoded = try #require(
                CGImageSourceCreateImageAtIndex(source, 0, nil)
            )
            #expect(decoded.width == entry.pixelSize)
            #expect(decoded.height == entry.pixelSize)
        }
        #expect(throws: GentleLoopIconRenderingError.self) {
            try GentleLoopAppIconSet.write(to: root.appending(path: "AppIcon"))
        }
    }

    @Test("An existing destination is refused and left exactly as it was")
    func existingDestinationIsPreserved() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.appending(
            path: "gentle-loop-iconset-preserve-\(UUID().uuidString)"
        )
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }

        // An existing directory with a sentinel inside.
        let directory = root.appending(path: "Existing.iconset")
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        let sentinel = directory.appending(path: "sentinel.txt")
        try Data("keep me".utf8).write(to: sentinel)
        #expect(throws: GentleLoopIconRenderingError.destinationExists(directory.path)) {
            try GentleLoopAppIconSet.write(to: directory)
        }
        #expect(try Data(contentsOf: sentinel) == Data("keep me".utf8))
        #expect(try fileManager.contentsOfDirectory(atPath: directory.path) == ["sentinel.txt"])

        // An existing regular file at the destination path.
        let file = root.appending(path: "File.iconset")
        try Data("plain file".utf8).write(to: file)
        #expect(throws: GentleLoopIconRenderingError.destinationExists(file.path)) {
            try GentleLoopAppIconSet.write(to: file)
        }
        #expect(try Data(contentsOf: file) == Data("plain file".utf8))

        // A symbolic link, even a dangling one, is never followed or replaced.
        let link = root.appending(path: "Link.iconset")
        let target = root.appending(path: "missing-target")
        try fileManager.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: GentleLoopIconRenderingError.destinationExists(link.path)) {
            try GentleLoopAppIconSet.write(to: link)
        }
        #expect(try fileManager.destinationOfSymbolicLink(atPath: link.path) == target.path)
        #expect(!fileManager.fileExists(atPath: target.path))
    }

    // MARK: Helpers

    private func polar(_ degrees: CGFloat) -> CGPoint {
        let radians = degrees * .pi / 180
        return CGPoint(x: 50 + 31 * cos(radians), y: 50 + 31 * sin(radians))
    }

    private func expect(
        _ pixel: PixelBuffer.Pixel,
        matches hex: UInt32,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let expected = (
            Int((hex >> 16) & 0xFF), Int((hex >> 8) & 0xFF), Int(hex & 0xFF)
        )
        #expect(pixel.a == 255, sourceLocation: sourceLocation)
        #expect(
            abs(pixel.r - expected.0) <= 2
                && abs(pixel.g - expected.1) <= 2
                && abs(pixel.b - expected.2) <= 2,
            "\(pixel) does not match \(String(hex, radix: 16))",
            sourceLocation: sourceLocation
        )
    }
}

/// Straight RGBA readback in a known layout.
private struct PixelBuffer {
    struct Pixel: CustomStringConvertible {
        let r: Int, g: Int, b: Int, a: Int
        var description: String { "rgba(\(r), \(g), \(b), \(a))" }
    }

    let width: Int
    let bytes: [UInt8]

    init(_ image: CGImage) throws {
        width = image.width
        var buffer = [UInt8](repeating: 0, count: image.width * image.height * 4)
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

    /// `y` counts rows from the top.
    func at(x: Int, y: Int) -> Pixel {
        let offset = (y * width + x) * 4
        return Pixel(
            r: Int(bytes[offset]), g: Int(bytes[offset + 1]),
            b: Int(bytes[offset + 2]), a: Int(bytes[offset + 3])
        )
    }

    /// A point in the tile's y-down 100-unit design space.
    func at(design point: CGPoint) -> Pixel {
        let frame = GentleLoopIconRenderer.tileFrame(canvasPixels: width)
        let unit = frame.width / 100
        return at(
            x: Int(frame.minX + point.x * unit),
            y: Int(frame.minY + point.y * unit)
        )
    }
}
