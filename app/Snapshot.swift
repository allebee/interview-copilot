import AppKit
import WebKit

/// Demo mode only (IC_DEMO): renders a window's views into a PNG, so README screenshots need no
/// Screen Recording permission. The HUD blur cannot be rendered offscreen; a solid background stands in.
enum Snapshot {
    static func save(_ root: NSView, to path: String, cornerRadius: CGFloat = 0, done: @escaping (String?) -> Void) {
        let webs = descendants(of: root).compactMap { $0 as? WKWebView }.filter { !$0.isHiddenOrHasHiddenAncestor }
        var shots: [(NSRect, NSImage)] = []

        func finish() {
            let b = root.bounds
            guard let base = root.bitmapImageRepForCachingDisplay(in: b),
                  let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: base.pixelsWide, pixelsHigh: base.pixelsHigh,
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            else { return done("cannot allocate bitmap") }
            root.cacheDisplay(in: b, to: base)
            out.size = b.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
            let clip = NSBezierPath(roundedRect: b, xRadius: cornerRadius, yRadius: cornerRadius)
            clip.addClip()
            let dark = root.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            NSColor(white: dark ? 0.1 : 0.93, alpha: 1).setFill()      // stands in for the HUD blur
            clip.fill()
            base.draw(in: b, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            for (r, img) in shots { img.draw(in: r) }
            NSGraphicsContext.restoreGraphicsState()
            do {
                try out.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                done(nil)
            } catch { done(error.localizedDescription) }
        }

        func next(_ i: Int) {
            guard i < webs.count else { return finish() }
            webs[i].takeSnapshot(with: nil) { img, _ in
                if let img { shots.append((webs[i].convert(webs[i].bounds, to: root), img)) }
                next(i + 1)
            }
        }
        next(0)
    }

    private static func descendants(of v: NSView) -> [NSView] { v.subviews + v.subviews.flatMap { descendants(of: $0) } }
}
