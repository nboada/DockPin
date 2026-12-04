// Renders Resources/AppIcon.icns: a Dock drawn as a row of white dots on a
// teal-to-blue gradient tile. Run: swift tools/make-icon.swift
import AppKit

let top = NSColor(srgbRed: 0x2E/255.0, green: 0xE6/255.0, blue: 0xC5/255.0, alpha: 1)
let bottom = NSColor(srgbRed: 0x1D/255.0, green: 0x5B/255.0, blue: 0xE0/255.0, alpha: 1)

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024

    // macOS icon grid: 824pt body centred in 1024 with a ~185pt corner radius.
    let tile = NSBezierPath(roundedRect: NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s),
                            xRadius: 185 * s, yRadius: 185 * s)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowOffset = NSSize(width: 0, height: -10 * s)
    shadow.shadowBlurRadius = 24 * s
    shadow.shadowColor = NSColor(white: 0, alpha: 0.28)
    shadow.set()
    bottom.setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: top, ending: bottom)!.draw(in: tile, angle: -45)

    // Dock: a frosted shelf holding a row of app dots.
    NSColor(white: 1, alpha: 0.22).setFill()
    NSBezierPath(roundedRect: NSRect(x: 232 * s, y: 432 * s, width: 560 * s, height: 160 * s),
                 xRadius: 80 * s, yRadius: 80 * s).fill()
    NSColor.white.setFill()
    for i in 0..<4 {
        NSBezierPath(ovalIn: NSRect(x: (284 + CGFloat(i) * 124) * s, y: 464 * s, width: 96 * s, height: 96 * s)).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let iconset = root.appendingPathComponent("build/AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
try! render(1024).write(to: root.appendingPathComponent("build/AppIcon-preview.png"))
