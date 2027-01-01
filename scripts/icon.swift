import AppKit

// Render each macOS icon representation from the same vector paths.
let directory = URL(fileURLWithPath: CommandLine.arguments[1])
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)!
        let context = NSGraphicsContext.current!.cgContext
        context.scaleBy(x: CGFloat(pixels)/1024, y: CGFloat(pixels)/1024)
        let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824),
                                xRadius: 187, yRadius: 187)
        NSGraphicsContext.saveGraphicsState()
        context.setShadow(offset: CGSize(width: 0, height: -CGFloat(pixels)/60),
                          blur: CGFloat(pixels)/35, color: NSColor.black.withAlphaComponent(0.23).cgColor)
        NSColor.black.setFill()
        tile.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(starting: NSColor(srgbRed: 0.08, green: 0.72, blue: 0.97, alpha: 1),
                   ending: NSColor(srgbRed: 0.13, green: 0.19, blue: 0.82, alpha: 1))!
            .draw(in: tile, angle: -65)
        NSColor.white.withAlphaComponent(0.28).setStroke()
        tile.lineWidth = 5
        tile.stroke()
        NSColor.white.setFill()
        for (i, height) in [140, 330, 516, 330, 140].enumerated() {
            let rect = NSRect(x: 228 + 120 * i, y: 512 - height / 2, width: 88, height: height)
            NSBezierPath(roundedRect: rect, xRadius: 44, yRadius: 44).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        let file = directory.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        try bitmap.representation(using: .png, properties: [:])!.write(to: file)
    }
}
