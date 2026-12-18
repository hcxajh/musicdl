// Draws the app icon (1024×1024 PNG): a dark rounded tile with a warm glow and white sound bars.
// Usage: swift tools/make-icon.swift <output.png>
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.png"
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()
guard let ctx = NSGraphicsContext.current?.cgContext else { fatalError("no graphics context") }

// macOS icons leave a margin: the tile is ~824 px on a 1024 px canvas
let inset: CGFloat = 100
let tile = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
let radius: CGFloat = tile.width * 0.2237
let shape = NSBezierPath(roundedRect: tile, xRadius: radius, yRadius: radius)

NSColor.clear.setFill()
NSRect(x: 0, y: 0, width: size, height: size).fill()

ctx.saveGState()
shape.addClip()
// background: deep plum to near-black
NSGradient(colors: [NSColor(red: 0.22, green: 0.13, blue: 0.34, alpha: 1),
                    NSColor(red: 0.07, green: 0.06, blue: 0.13, alpha: 1)])!
    .draw(in: tile, angle: -90)
// glows: warm from the top-left, pink from the bottom-right
func glow(_ colors: [NSColor], center: NSPoint, radius: CGFloat) {
    NSGradient(colors: colors, atLocations: [0, 1], colorSpace: .deviceRGB)!
        .draw(fromCenter: center, radius: 0, toCenter: center, radius: radius, options: [])
}
glow([NSColor(red: 1.0, green: 0.50, blue: 0.30, alpha: 0.75), NSColor(red: 1.0, green: 0.50, blue: 0.30, alpha: 0.0)],
     center: NSPoint(x: tile.minX + tile.width * 0.28, y: tile.maxY - tile.height * 0.22), radius: tile.width * 0.9)
glow([NSColor(red: 1.0, green: 0.30, blue: 0.55, alpha: 0.55), NSColor(red: 1.0, green: 0.30, blue: 0.55, alpha: 0.0)],
     center: NSPoint(x: tile.maxX - tile.width * 0.25, y: tile.minY + tile.height * 0.2), radius: tile.width * 0.8)

// the bars (the same mark the web player uses)
let heights: [CGFloat] = [0.22, 0.44, 0.66, 0.40, 0.54, 0.30]
let barWidth = tile.width * 0.072
let gap = tile.width * 0.046
let total = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * gap
var x = tile.midX - total / 2
for (i, h) in heights.enumerated() {
    let barHeight = tile.height * h
    let bar = NSBezierPath(roundedRect: NSRect(x: x, y: tile.midY - barHeight / 2, width: barWidth, height: barHeight),
                           xRadius: barWidth / 2, yRadius: barWidth / 2)
    NSColor.white.withAlphaComponent(i == 2 ? 1.0 : 0.92).setFill()
    bar.fill()
    x += barWidth + gap
}
ctx.restoreGState()
image.unlockFocus()

guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else { fatalError("cannot encode png") }
try png.write(to: URL(fileURLWithPath: out))
print(out)
