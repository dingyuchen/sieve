// Generates the app icon and Safari extension icons with Core Graphics.
// Usage: swift scripts/make-icons.swift [repo-root]
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath)

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: r, green: g, blue: b, alpha: a)
}

/// Draws a sieve (bowl with a grid of holes). `opaque` icons get a gradient background
/// and no alpha channel, as the App Store requires for the app icon.
func render(size: Int, opaque: Bool, glyph: CGColor, to url: URL) {
    let space = CGColorSpaceCreateDeviceRGB()
    let info = opaque ? CGImageAlphaInfo.noneSkipLast.rawValue : CGImageAlphaInfo.premultipliedLast.rawValue
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info)!
    let s = CGFloat(size)
    if opaque {
        let gradient = CGGradient(colorsSpace: space, colors: [color(0.10, 0.62, 0.48), color(0.05, 0.33, 0.42)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])
    }
    let inset = s * (opaque ? 0.2 : 0.06)
    let w = s - inset * 2
    let top = s - inset - w * 0.12
    let bowl = CGMutablePath()
    bowl.move(to: CGPoint(x: inset, y: top))
    bowl.addLine(to: CGPoint(x: inset + w, y: top))
    bowl.addCurve(to: CGPoint(x: s / 2, y: inset), control1: CGPoint(x: inset + w, y: top - w * 0.55), control2: CGPoint(x: s / 2 + w * 0.28, y: inset))
    bowl.addCurve(to: CGPoint(x: inset, y: top), control1: CGPoint(x: s / 2 - w * 0.28, y: inset), control2: CGPoint(x: inset, y: top - w * 0.55))
    bowl.closeSubpath()
    ctx.setFillColor(glyph)
    ctx.addPath(bowl)
    ctx.fillPath()

    let r = w * 0.055
    if opaque { ctx.setFillColor(color(0.07, 0.46, 0.45)) } else { ctx.setBlendMode(.clear) }
    for row in 0..<3 {
        let count = 4 - row
        let y = top - w * 0.16 - CGFloat(row) * w * 0.17
        for i in 0..<count {
            let x = s / 2 + (CGFloat(i) - CGFloat(count - 1) / 2) * w * 0.19
            ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
        }
    }
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
}

let appIcon = root.appendingPathComponent("App/Assets.xcassets/AppIcon.appiconset")
try! FileManager.default.createDirectory(at: appIcon, withIntermediateDirectories: true)
render(size: 1024, opaque: true, glyph: color(1, 1, 1), to: appIcon.appendingPathComponent("AppIcon.png"))

let ext = root.appendingPathComponent("Extensions/WebExtension/Resources")
for size in [48, 96, 128, 256, 512] {
    render(size: size, opaque: true, glyph: color(1, 1, 1), to: ext.appendingPathComponent("icon-\(size).png"))
}
for size in [16, 19, 32, 38, 48, 72] {
    render(size: size, opaque: false, glyph: color(0.25, 0.25, 0.27), to: ext.appendingPathComponent("toolbar-icon-\(size).png"))
}
print("icons written")
