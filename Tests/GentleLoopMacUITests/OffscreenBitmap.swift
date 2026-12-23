import AppKit

/// Offscreen rendering tests draw at two pixels per point on every machine.
///
/// A window takes its scale from the display, and both the bitmap from
/// `bitmapImageRepForCachingDisplay(in:)` and the text of a SwiftUI view hosted
/// in the window follow the window. Left to the machine, a test renders at 1x
/// on a non-Retina or headless one (a CI runner, for one) and at 2x on a Retina
/// one, and text recognition misreads small text at 1x. A 2x bitmap alone is
/// not enough: the text is still drawn at the window's scale and scaled up.
private let offscreenScale: CGFloat = 2

/// A window whose content is rasterized at the fixed offscreen scale, whatever
/// display the machine has. Tests never place it on a display.
final class OffscreenWindow: NSWindow {
    override var backingScaleFactor: CGFloat { offscreenScale }
}

extension NSView {
    /// A bitmap for `cacheDisplay(in:to:)` at the fixed offscreen scale, also
    /// when the view sits in a window that is not an `OffscreenWindow`. Mount
    /// the view in an `OffscreenWindow` so its text is drawn at that scale too.
    @MainActor
    func offscreenBitmap(in rect: NSRect) -> NSBitmapImageRep? {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int((rect.width * offscreenScale).rounded()),
            pixelsHigh: Int((rect.height * offscreenScale).rounded()),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        // Same color space as the bitmap AppKit would make. The size in points
        // is what makes the drawing scale two; it is set on the bitmap returned.
        let colorSpace = bitmapImageRepForCachingDisplay(in: rect)?.colorSpace
        let result = colorSpace.flatMap { bitmap.retagging(with: $0) } ?? bitmap
        result.size = rect.size
        return result
    }
}
