import AppKit
import CoreImage
import WebKit

/// Demo mode only (IC_DEMO): renders a window into a PNG from its own views, so README screenshots need no
/// Screen Recording permission. With `backdrop`, the window is drawn as translucent glass over a generated
/// background (the live HUD blur cannot be captured offscreen); without it, over a solid fill.
enum Snapshot {
    static func save(_ root: NSView, to path: String, cornerRadius: CGFloat = 0, backdrop: Bool = false,
                     done: @escaping (String?) -> Void) {
        let webs = descendants(of: root).compactMap { $0 as? WKWebView }.filter { !$0.isHiddenOrHasHiddenAncestor }
        var shots: [(NSRect, NSImage)] = []

        func finish() {
            let b = root.bounds
            let scale = root.window?.backingScaleFactor ?? 2
            let margin: CGFloat = backdrop ? 56 : 0
            let size = NSSize(width: b.width + 2 * margin, height: b.height + 2 * margin)
            guard let out = bitmap(size, scale) else { return done("cannot allocate bitmap") }
            let win = b.offsetBy(dx: margin, dy: margin)
            let shape = NSBezierPath(roundedRect: win, xRadius: cornerRadius, yRadius: cornerRadius)
            let dark = root.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
            if backdrop, let bg = makeBackdrop(size, scale) {
                bg.draw(in: NSRect(origin: .zero, size: size))
                NSGraphicsContext.saveGraphicsState()          // drop shadow under the window
                let sh = NSShadow()
                sh.shadowBlurRadius = 28
                sh.shadowOffset = NSSize(width: 0, height: -10)
                sh.shadowColor = NSColor.black.withAlphaComponent(0.45)
                sh.set()
                NSColor.black.withAlphaComponent(0.3).setFill()
                shape.fill()
                NSGraphicsContext.restoreGraphicsState()
                NSGraphicsContext.saveGraphicsState()          // frosted glass: blurred backdrop + tint
                shape.addClip()
                if let frosted = blurred(bg, radius: 22 * scale) { frosted.draw(in: NSRect(origin: .zero, size: size)) }
                NSColor(white: dark ? 0.06 : 0.97, alpha: dark ? 0.58 : 0.6).setFill()
                shape.fill()
                NSGraphicsContext.restoreGraphicsState()
            } else {
                NSColor(white: dark ? 0.1 : 0.93, alpha: 1).setFill()
                shape.fill()
            }
            NSGraphicsContext.saveGraphicsState()
            shape.addClip()
            for v in root.subviews where !v.isHidden {        // the views, not the HUD effect view itself
                guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
                v.cacheDisplay(in: v.bounds, to: rep)
                rep.draw(in: v.frame.offsetBy(dx: margin, dy: margin), from: .zero, operation: .sourceOver,
                         fraction: 1, respectFlipped: true, hints: nil)
            }
            for (r, img) in shots { img.draw(in: r.offsetBy(dx: margin, dy: margin)) }
            NSGraphicsContext.restoreGraphicsState()
            if backdrop {
                NSColor.white.withAlphaComponent(dark ? 0.18 : 0.5).setStroke()
                shape.lineWidth = 1
                shape.stroke()
            }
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

    private static func bitmap(_ size: NSSize, _ scale: CGFloat) -> NSBitmapImageRep? {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        rep?.size = size
        return rep
    }

    /// A neutral "desktop": colour gradient, soft blobs and two generic document windows, so the glass shows through.
    private static func makeBackdrop(_ size: NSSize, _ scale: CGFloat) -> NSBitmapImageRep? {
        guard let rep = bitmap(size, scale) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let all = NSRect(origin: .zero, size: size)
        NSGradient(colors: [NSColor(srgbRed: 0.09, green: 0.14, blue: 0.36, alpha: 1),
                            NSColor(srgbRed: 0.36, green: 0.16, blue: 0.48, alpha: 1),
                            NSColor(srgbRed: 0.04, green: 0.42, blue: 0.46, alpha: 1)])?.draw(in: all, angle: -32)
        for (x, y, r, c) in [(0.18, 0.78, 0.30, NSColor.systemPink), (0.82, 0.25, 0.34, NSColor.systemTeal),
                             (0.55, 0.55, 0.22, NSColor.systemOrange), (0.12, 0.2, 0.2, NSColor.systemBlue)] {
            let d = r * max(size.width, size.height)
            c.withAlphaComponent(0.55).setFill()
            NSBezierPath(ovalIn: NSRect(x: x * size.width - d / 2, y: y * size.height - d / 2, width: d, height: d)).fill()
        }
        func doc(_ f: NSRect) {
            NSColor.white.withAlphaComponent(0.92).setFill()
            NSBezierPath(roundedRect: f, xRadius: 10, yRadius: 10).fill()
            NSColor(white: 0.85, alpha: 1).setFill()
            NSBezierPath(rect: NSRect(x: f.minX, y: f.maxY - 22, width: f.width, height: 22)).fill()
            var y = f.maxY - 48
            var i = 0
            while y > f.minY + 16 {
                let w = f.width * [0.8, 0.62, 0.72, 0.45, 0.68][i % 5]
                (i % 4 == 0 ? NSColor.systemBlue.withAlphaComponent(0.55) : NSColor(white: 0.55, alpha: 1)).setFill()
                NSBezierPath(roundedRect: NSRect(x: f.minX + 18, y: y, width: w - 36, height: 7), xRadius: 3, yRadius: 3).fill()
                y -= 19
                i += 1
            }
        }
        doc(NSRect(x: size.width * 0.02, y: size.height * 0.30, width: size.width * 0.55, height: size.height * 0.62))
        doc(NSRect(x: size.width * 0.50, y: size.height * 0.04, width: size.width * 0.46, height: size.height * 0.48))
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    private static func blurred(_ rep: NSBitmapImageRep, radius: CGFloat) -> NSImage? {
        guard let ci = CIImage(bitmapImageRep: rep) else { return nil }
        let blur = ci.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: ci.extent)
        let ciRep = NSCIImageRep(ciImage: blur)
        let img = NSImage(size: rep.size)
        img.addRepresentation(ciRep)
        return img
    }

    private static func descendants(of v: NSView) -> [NSView] { v.subviews + v.subviews.flatMap { descendants(of: $0) } }
}
