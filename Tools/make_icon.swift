// Draws the Awake app icon as a 1024x1024 PNG.
//
//   swift Tools/make_icon.swift <out.png>           classic icon (.icns): coffee rounded square + white cup
//   swift Tools/make_icon.swift <out.png> --layer   macOS 26 layer: white cup on transparent, full-bleed
//                                                   canvas (fill, shape and glass come from Icon/AppIcon.icon)
import AppKit

let args = CommandLine.arguments
let out = args.count > 1 ? args[1] : "icon.png"
let layerOnly = args.contains("--layer")
let size: CGFloat = 1024

guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
    fatalError("could not create bitmap")
}
rep.size = NSSize(width: size, height: size)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

func withShadow(_ color: NSColor, dy: CGFloat, blur: CGFloat, _ draw: () -> Void) {
    NSGraphicsContext.saveGraphicsState()
    let s = NSShadow()
    s.shadowColor = color
    s.shadowOffset = NSSize(width: 0, height: dy)
    s.shadowBlurRadius = blur
    s.set()
    draw()
    NSGraphicsContext.restoreGraphicsState()
}

if !layerOnly {
    // macOS icon grid: 824pt body centered on the 1024 canvas.
    let body = NSRect(x: 100, y: 100, width: 824, height: 824)
    let shape = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
    withShadow(NSColor.black.withAlphaComponent(0.28), dy: -12, blur: 28) {
        NSColor(red: 0.30, green: 0.19, blue: 0.12, alpha: 1).setFill()
        shape.fill()
    }
    // Coffee gradient, same colors as Icon/AppIcon.icon.
    NSGradient(colors: [
        NSColor(red: 0.56, green: 0.39, blue: 0.27, alpha: 1),
        NSColor(red: 0.25, green: 0.15, blue: 0.09, alpha: 1),
    ])!.draw(in: shape, angle: -90)
    // Soft highlight on the top half.
    NSGraphicsContext.saveGraphicsState()
    shape.addClip()
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.22), NSColor.white.withAlphaComponent(0)])!
        .draw(in: NSRect(x: body.minX, y: body.midY, width: body.width, height: body.height / 2), angle: -90)
    NSGraphicsContext.restoreGraphicsState()
}

// White cup. Full-bleed layer scales it up to match the 824pt body of the classic icon.
let pointSize: CGFloat = layerOnly ? 540 : 440
let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
    .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
guard let cup = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: nil)?
    .withSymbolConfiguration(config) else { fatalError("SF Symbol not found") }
let rect = NSRect(x: (size - cup.size.width) / 2, y: (size - cup.size.height) / 2 - (layerOnly ? 12 : 10),
                  width: cup.size.width, height: cup.size.height)
if layerOnly {
    cup.draw(in: rect)   // the system adds its own shadow
} else {
    withShadow(NSColor(red: 0.12, green: 0.06, blue: 0.02, alpha: 0.45), dy: -8, blur: 16) { cup.draw(in: rect) }
}

NSGraphicsContext.restoreGraphicsState()
guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("png encode failed") }
try! png.write(to: URL(fileURLWithPath: out))
