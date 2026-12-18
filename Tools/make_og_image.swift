// Renders the 1200x630 social preview (Open Graph / Twitter card) for the website.
// Usage: swift Tools/make_og_image.swift <app-icon-1024.png> <output.png>
// The icon comes from `swift Tools/make_icon.swift <path>`.
import AppKit

let args = CommandLine.arguments
guard args.count > 2, let icon = NSImage(contentsOfFile: args[1]) else {
    fatalError("usage: make_og_image.swift <icon.png> <output.png>")
}
let W: CGFloat = 1200, H: CGFloat = 630

guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W), pixelsHigh: Int(H),
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
    fatalError("could not create bitmap")
}
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

let coffee = NSColor(red: 0.435, green: 0.306, blue: 0.216, alpha: 1)
let roast  = NSColor(red: 0.25, green: 0.15, blue: 0.09, alpha: 1)
let muted  = NSColor(red: 0.49, green: 0.40, blue: 0.34, alpha: 1)
func y(_ top: CGFloat) -> CGFloat { H - top }   // layout uses top-left y

// Backdrop: cream to latte, like the site and the DMG.
NSGradient(colors: [
    NSColor(red: 0.98, green: 0.95, blue: 0.91, alpha: 1),
    NSColor(red: 0.92, green: 0.85, blue: 0.77, alpha: 1),
])!.draw(in: NSRect(x: 0, y: 0, width: W, height: H), angle: -90)

// App icon on the right.
icon.draw(in: NSRect(x: 700, y: y(555), width: 440, height: 440))

func rounded(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
    let f = NSFont.systemFont(ofSize: size, weight: weight)
    return f.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: size) } ?? f
}
func text(_ s: String, x: CGFloat, top: CGFloat, font: NSFont, color: NSColor) {
    let str = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
    str.draw(at: NSPoint(x: x, y: y(top) - str.size().height))
}

// Menu bar pill, as the app shows it while active.
let pillText = NSAttributedString(string: "14:59",
                                  attributes: [.font: rounded(30, .semibold), .foregroundColor: NSColor.white])
let pill = NSRect(x: 80, y: y(150), width: pillText.size().width + 96, height: 56)
coffee.setFill()
NSBezierPath(roundedRect: pill, xRadius: 28, yRadius: 28).fill()
if let cup = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: nil)?
    .withSymbolConfiguration(.init(pointSize: 24, weight: .semibold)) {
    let white = NSImage(size: cup.size, flipped: false) { r in
        cup.draw(in: r); NSColor.white.set(); r.fill(using: .sourceAtop); return true
    }
    white.draw(in: NSRect(x: pill.minX + 24, y: pill.midY - cup.size.height / 2,
                          width: cup.size.width, height: cup.size.height))
}
pillText.draw(at: NSPoint(x: pill.minX + 64, y: pill.midY - pillText.size().height / 2))

text("Awake", x: 76, top: 190, font: rounded(110, .bold), color: roast)
text("Keep your Mac awake", x: 80, top: 330, font: rounded(48, .semibold), color: coffee)
text("from the menu bar.", x: 80, top: 388, font: rounded(48, .semibold), color: coffee)
text("Timers · live countdown · launch at login", x: 80, top: 478, font: rounded(28, .medium), color: muted)
text("Free and open source · macOS 14+ · amitj.me/awake", x: 80, top: 528, font: rounded(24, .regular), color: muted)

NSGraphicsContext.restoreGraphicsState()
guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("png encode failed") }
try! png.write(to: URL(fileURLWithPath: args[2]))
