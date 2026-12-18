// Renders the DMG window background: latte backdrop, title, dashed arrow from the
// app slot to the Applications slot, faint coffee beans.
// Usage: swift Tools/make_dmg_background.swift <output.png> <scale>
// Layout is in points for a 660x420 window; icons sit at (165, 215) and (495, 215).
import AppKit

let args = CommandLine.arguments
let out = args.count > 1 ? args[1] : "background.png"
let scale = args.count > 2 ? CGFloat(Double(args[2]) ?? 1) : 1
let W: CGFloat = 660, H: CGFloat = 420

guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                 pixelsWide: Int(W * scale), pixelsHigh: Int(H * scale),
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
    fatalError("could not create bitmap")
}
rep.size = NSSize(width: W, height: H)   // draw in points; rep handles pixel scale

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

let coffee = NSColor(red: 0.435, green: 0.306, blue: 0.216, alpha: 1)
let roast  = NSColor(red: 0.25, green: 0.15, blue: 0.09, alpha: 1)

// Helper: AppKit origin is bottom-left; layout below uses top-left y.
func y(_ top: CGFloat) -> CGFloat { H - top }

// Backdrop: cream to latte.
NSGradient(colors: [
    NSColor(red: 0.98, green: 0.95, blue: 0.91, alpha: 1),
    NSColor(red: 0.92, green: 0.85, blue: 0.77, alpha: 1),
])!.draw(in: NSRect(x: 0, y: 0, width: W, height: H), angle: -90)

// Faint coffee beans scattered near the edges.
func bean(at c: NSPoint, size s: CGFloat, angle: CGFloat, alpha: CGFloat) {
    NSGraphicsContext.saveGraphicsState()
    let t = NSAffineTransform()
    t.translateX(by: c.x, yBy: c.y)
    t.rotate(byDegrees: angle)
    t.concat()
    let oval = NSBezierPath(ovalIn: NSRect(x: -s / 2, y: -s * 0.36, width: s, height: s * 0.72))
    coffee.withAlphaComponent(alpha).setFill()
    oval.fill()
    let crease = NSBezierPath()
    crease.move(to: NSPoint(x: -s * 0.38, y: 0))
    crease.curve(to: NSPoint(x: s * 0.38, y: 0),
                 controlPoint1: NSPoint(x: -s * 0.1, y: s * 0.16),
                 controlPoint2: NSPoint(x: s * 0.1, y: -s * 0.16))
    crease.lineWidth = s * 0.07
    crease.lineCapStyle = .round
    NSColor(red: 0.98, green: 0.95, blue: 0.91, alpha: alpha * 2.2).setStroke()
    crease.stroke()
    NSGraphicsContext.restoreGraphicsState()
}
let beans: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [   // x, top, size, angle
    (48, 46, 34, 25), (92, 92, 22, -40), (612, 52, 30, -20), (575, 105, 18, 50),
    (40, 372, 26, 70), (618, 360, 36, 15), (570, 392, 20, -60), (110, 395, 16, 35),
]
for (bx, bt, bs, ba) in beans { bean(at: NSPoint(x: bx, y: y(bt)), size: bs, angle: ba, alpha: 0.10) }

// Text helper, centered on x.
func text(_ s: String, top: CGFloat, size: CGFloat, weight: NSFont.Weight, color: NSColor, kern: CGFloat = 0) {
    var font = NSFont.systemFont(ofSize: size, weight: weight)
    if let rounded = font.fontDescriptor.withDesign(.rounded) { font = NSFont(descriptor: rounded, size: size) ?? font }
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .kern: kern]
    let str = NSAttributedString(string: s, attributes: attrs)
    let sz = str.size()
    str.draw(at: NSPoint(x: (W - sz.width) / 2, y: y(top) - sz.height))
}

text("Awake", top: 34, size: 34, weight: .bold, color: roast, kern: 0.5)
text("Drag the cup into Applications to install", top: 82, size: 14, weight: .medium,
     color: coffee.withAlphaComponent(0.85))

// Soft tiles behind each icon and its name. Finder draws the 128pt icon at 151-279
// and the 13pt label at about 288-306, so the tile spans 133-323 with even padding.
for cx in [CGFloat(165), 495] {
    let r = NSRect(x: cx - 88, y: y(323), width: 176, height: 190)
    NSColor.white.withAlphaComponent(0.35).setFill()
    NSBezierPath(roundedRect: r, xRadius: 36, yRadius: 36).fill()
}

// Dashed arc arrow between the slots.
let start = NSPoint(x: 262, y: y(205)), end = NSPoint(x: 392, y: y(205))
let arc = NSBezierPath()
arc.move(to: start)
arc.curve(to: end, controlPoint1: NSPoint(x: 300, y: y(160)), controlPoint2: NSPoint(x: 354, y: y(160)))
arc.lineWidth = 4
arc.lineCapStyle = .round
arc.setLineDash([2, 10], count: 2, phase: 0)
coffee.setStroke()
arc.stroke()

// Arrowhead aligned to the curve's end tangent.
let tangent = atan2(end.y - y(160), end.x - 354)
let head = NSBezierPath()
let len: CGFloat = 16, spread: CGFloat = .pi / 6
head.move(to: NSPoint(x: end.x - len * cos(tangent - spread), y: end.y - len * sin(tangent - spread)))
head.line(to: end)
head.line(to: NSPoint(x: end.x - len * cos(tangent + spread), y: end.y - len * sin(tangent + spread)))
head.lineWidth = 4
head.lineCapStyle = .round
head.lineJoinStyle = .round
coffee.setStroke()
head.stroke()

// Footer.
text("Keeps your Mac awake  ·  Timers  ·  Launch at login", top: 374, size: 11, weight: .medium,
     color: coffee.withAlphaComponent(0.6), kern: 0.3)

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("png encode failed") }
try! png.write(to: URL(fileURLWithPath: out))
print("Wrote \(out)")
