// Renders Beacon's app icon into an .iconset folder.
//   swift tools/make-icon.swift <output.iconset> [artwork.png]
// With no artwork, draws the built-in design. With a square PNG (ideally
// 1024x1024), uses that instead and only does the resizing.
import AppKit

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    print("usage: make-icon.swift <output.iconset> [artwork.png]")
    exit(2)
}
let outputFolder = URL(fileURLWithPath: arguments[1], isDirectory: true)
let artwork = arguments.count > 2 ? NSImage(contentsOfFile: arguments[2]) : nil
if arguments.count > 2, artwork == nil {
    print("could not read \(arguments[2])")
    exit(1)
}

/// Draws the built-in design into a square of `side` points.
func drawBuiltIn(side: CGFloat) {
    // macOS icon grid: the rounded square sits inside a ~10% margin.
    let inset = side * 0.098
    let tile = NSRect(x: inset, y: inset, width: side - inset * 2, height: side - inset * 2)
    let shape = NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225)

    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
    shadow.shadowBlurRadius = side * 0.02
    shadow.shadowOffset = NSSize(width: 0, height: -side * 0.01)
    shadow.set()
    NSColor.black.setFill()
    shape.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGradient(colors: [
        NSColor(srgbRed: 0.16, green: 0.20, blue: 0.42, alpha: 1),
        NSColor(srgbRed: 0.05, green: 0.06, blue: 0.16, alpha: 1),
    ])?.draw(in: shape, angle: -90)

    // A warm glow behind the lamp.
    NSGraphicsContext.saveGraphicsState()
    shape.addClip()
    let glowCenter = NSPoint(x: tile.midX, y: tile.midY + tile.height * 0.08)
    NSGradient(colors: [
        NSColor(srgbRed: 1.0, green: 0.72, blue: 0.25, alpha: 0.55),
        NSColor(srgbRed: 1.0, green: 0.72, blue: 0.25, alpha: 0),
    ])?.draw(fromCenter: glowCenter, radius: 0, toCenter: glowCenter, radius: tile.width * 0.5, options: [])
    NSGraphicsContext.restoreGraphicsState()

    let configuration = NSImage.SymbolConfiguration(pointSize: tile.width * 0.5, weight: .semibold)
        .applying(NSImage.SymbolConfiguration(paletteColors: [
            NSColor(srgbRed: 1.0, green: 0.86, blue: 0.55, alpha: 1),
        ]))
    let symbol = NSImage(systemSymbolName: "light.beacon.max.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(configuration)
    if let symbol {
        let scale = min(tile.width * 0.68 / symbol.size.width, tile.height * 0.68 / symbol.size.height)
        let size = NSSize(width: symbol.size.width * scale, height: symbol.size.height * scale)
        symbol.draw(in: NSRect(x: tile.midX - size.width / 2, y: tile.midY - size.height / 2,
                               width: size.width, height: size.height))
    }
}

func png(pixels: Int) -> Data? {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    let side = CGFloat(pixels)
    if let artwork {
        artwork.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
    } else {
        drawBuiltIn(side: side)
    }
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])
}

try FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
// The file names and sizes iconutil expects.
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
        guard let data = png(pixels: points * scale) else {
            print("could not render \(name)")
            exit(1)
        }
        try data.write(to: outputFolder.appendingPathComponent(name))
    }
}
