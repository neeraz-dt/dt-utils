// Draws the app icon: macOS rounded square, warm red gradient, white beacon.
//   swift make-icon.swift <out.png>     (1024×1024; build.zsh turns it into AppIcon.icns)
import AppKit

let px = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// Apple's icon grid: 824×824 body centered on a 1024 canvas, corner radius ~185.
let body = NSRect(x: 100, y: 100, width: 824, height: 824)
let shape = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)

NSGraphicsContext.saveGraphicsState()
let drop = NSShadow()
drop.shadowColor = NSColor.black.withAlphaComponent(0.35)
drop.shadowBlurRadius = 28
drop.shadowOffset = NSSize(width: 0, height: -14)
drop.set()
NSColor.black.setFill()
shape.fill()
NSGraphicsContext.restoreGraphicsState()

NSGradient(colors: [NSColor(srgbRed: 1.00, green: 0.47, blue: 0.30, alpha: 1),
                    NSColor(srgbRed: 0.93, green: 0.22, blue: 0.24, alpha: 1),
                    NSColor(srgbRed: 0.70, green: 0.08, blue: 0.22, alpha: 1)])!
    .draw(in: shape, angle: -90)

// Soft top light and a thin inner edge.
NSGraphicsContext.saveGraphicsState()
shape.addClip()
NSGradient(colors: [NSColor.white.withAlphaComponent(0.28), NSColor.white.withAlphaComponent(0)])!
    .draw(in: NSRect(x: 100, y: 480, width: 824, height: 444), angle: -90)
NSGraphicsContext.restoreGraphicsState()
NSColor.white.withAlphaComponent(0.18).setStroke()
let edge = NSBezierPath(roundedRect: body.insetBy(dx: 2, dy: 2), xRadius: 183, yRadius: 183)
edge.lineWidth = 4
edge.stroke()

// White beacon with a gentle shadow.
let name = NSImage(systemSymbolName: "light.beacon.max.fill", accessibilityDescription: nil) != nil
    ? "light.beacon.max.fill" : "exclamationmark.triangle.fill"
let cfg = NSImage.SymbolConfiguration(pointSize: 430, weight: .semibold)
    .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
let sym = NSImage(systemSymbolName: name, accessibilityDescription: nil)!.withSymbolConfiguration(cfg)!
let s = sym.size
let r = NSRect(x: (CGFloat(px) - s.width) / 2, y: (CGFloat(px) - s.height) / 2 - 6, width: s.width, height: s.height)
NSGraphicsContext.saveGraphicsState()
let glow = NSShadow()
glow.shadowColor = NSColor(srgbRed: 0.45, green: 0.02, blue: 0.10, alpha: 0.45)
glow.shadowBlurRadius = 24
glow.shadowOffset = NSSize(width: 0, height: -10)
glow.set()
sym.draw(in: r)
NSGraphicsContext.restoreGraphicsState()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
print("symbol: \(name)")
