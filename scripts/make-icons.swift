// Generates the Safari extension icons from the app icon, plus a monochrome toolbar glyph.
// App/Assets.xcassets/AppIcon.appiconset/AppIcon.png (1024x1024) is the source of truth;
// this script never writes it.
// Usage: swift scripts/make-icons.swift [repo-root]
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath)
let space = CGColorSpaceCreateDeviceRGB()

func write(_ ctx: CGContext, to url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("could not write \(url.path)") }
}

/// The iOS app-icon outline: a superellipse (|x|^5 + |y|^5 = 1), which closely matches
/// the continuous-corner squircle iOS masks app icons with.
func squircle(size s: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let n: CGFloat = 5, r = s / 2, steps = 720
    for i in 0..<steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t), sn = sin(t)
        let p = CGPoint(x: r + r * copysign(pow(abs(c), 2 / n), c), y: r + r * copysign(pow(abs(sn), 2 / n), sn))
        i == 0 ? path.move(to: p) : path.addLine(to: p)
    }
    path.closeSubpath()
    return path
}

/// Downscales the app icon and masks it to the app-icon shape. Safari shows the extension's
/// manifest icons as-is (unlike app icons, which iOS masks), so without the mask Sieve
/// Advanced is the one square icon among the rounded content blockers in Manage Extensions.
func resize(_ image: CGImage, size: Int, to url: URL) {
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.addPath(squircle(size: CGFloat(size)))
    ctx.clip()
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
    write(ctx, to: url)
}

/// Draws the colander from the app icon (dish, loop handles, perforations) as a solid
/// glyph with transparent holes. Geometry is in the app icon's 1024-point, y-down space.
func toolbar(size: Int, glyph: CGColor, to url: URL) {
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let s = CGFloat(size)
    let view: CGFloat = 850  // square crop around the glyph, ~6% margin each side
    ctx.translateBy(x: 0, y: s)
    ctx.scaleBy(x: s / view, y: -s / view)
    ctx.translateBy(x: (view - 1024) / 2, y: (view - 1024) / 2)

    ctx.setStrokeColor(glyph)
    ctx.setFillColor(glyph)
    ctx.setLineWidth(46)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    for flip: CGFloat in [1, -1] {
        ctx.saveGState()
        if flip < 0 { ctx.translateBy(x: 1024, y: 0); ctx.scaleBy(x: -1, y: 1) }
        let handle = CGMutablePath()
        handle.move(to: CGPoint(x: 265, y: 406))
        handle.addLine(to: CGPoint(x: 184, y: 450))
        handle.addQuadCurve(to: CGPoint(x: 164, y: 482), control: CGPoint(x: 164, y: 460))
        handle.addLine(to: CGPoint(x: 164, y: 542))
        handle.addQuadCurve(to: CGPoint(x: 184, y: 574), control: CGPoint(x: 164, y: 564))
        handle.addLine(to: CGPoint(x: 265, y: 618))
        ctx.addPath(handle)
        ctx.strokePath()
        ctx.restoreGState()
    }
    ctx.fillEllipse(in: CGRect(x: 512 - 282, y: 512 - 282, width: 564, height: 564))

    // Fewer, larger holes than the app icon so they stay open when small:
    // a centre hole and a ring of 6, plus an outer ring of 8 from 32px up.
    ctx.setBlendMode(.clear)
    func hole(_ angle: CGFloat, _ dist: CGFloat, _ r: CGFloat) {
        let c = CGPoint(x: 512 + dist * sin(angle), y: 512 - dist * cos(angle))
        ctx.fillEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
    }
    if size < 32 {
        hole(0, 0, 58)
        for i in 0..<6 { hole(CGFloat(i) * .pi / 3, 160, 52) }
    } else {
        hole(0, 0, 36)
        for i in 0..<6 { hole(CGFloat(i) * .pi / 3, 98, 32) }
        for i in 0..<8 { hole(CGFloat(i) * .pi / 4 + .pi / 8, 196, 30) }
    }
    write(ctx, to: url)
}

let appIconURL = root.appendingPathComponent("App/Assets.xcassets/AppIcon.appiconset/AppIcon.png")
guard let source = CGImageSourceCreateWithURL(appIconURL as CFURL, nil),
      let appIcon = CGImageSourceCreateImageAtIndex(source, 0, nil) else { fatalError("missing \(appIconURL.path)") }

let ext = root.appendingPathComponent("Extensions/WebExtension/Resources")
for size in [48, 96, 128, 256, 512] {
    resize(appIcon, size: size, to: ext.appendingPathComponent("icon-\(size).png"))
}
for size in [16, 19, 32, 38, 48, 72] {
    toolbar(size: size, glyph: CGColor(red: 0.25, green: 0.25, blue: 0.27, alpha: 1), to: ext.appendingPathComponent("toolbar-icon-\(size).png"))
}
print("icons written")
