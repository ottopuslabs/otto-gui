// Draws packaging/AppIcon.icns: `swift packaging/icon.swift`. The mark is the one in OttoMark (Chrome.swift).
import AppKit

func draw(_ pixels: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let c = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    c.translateBy(x: 0, y: CGFloat(pixels)); c.scaleBy(x: CGFloat(pixels) / 1024, y: -CGFloat(pixels) / 1024) // 1024 units, y down
    NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
    func grey(_ white: CGFloat) -> NSColor { NSColor(white: white, alpha: 1) }

    // Apple's icon grid: an 824 tile with room for its shadow.
    let rect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tile = NSBezierPath(roundedRect: rect, xRadius: 186, yRadius: 186)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10 * CGFloat(pixels) / 1024), blur: 24 * CGFloat(pixels) / 1024, color: NSColor.black.withAlphaComponent(0.3).cgColor)
    grey(0.1).setFill(); tile.fill()
    c.restoreGState()
    tile.addClip()
    NSGradient(colors: [grey(0.29), grey(0.08)])!.draw(in: rect, angle: 90)

    // 24 units, as in OttoMark; larger on the tile where pixels are few.
    let s: CGFloat = pixels <= 32 ? 33 : 28
    c.translateBy(x: 512 - 12 * s, y: 512 - 12.2 * s); c.scaleBy(x: s, y: s)
    c.setStrokeColor(.white); c.setLineCap(.round); c.setLineWidth(2.4)
    for m: CGFloat in [1, -1] {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: 12 + x * m, y: y) }
        c.move(to: p(2.45, 11.85)); c.addLine(to: p(2.45, 20.4))
        c.move(to: p(0, 11.85)); c.addArc(tangent1End: p(7.35, 11.85), tangent2End: p(7.35, 17.6), radius: 3.2); c.addLine(to: p(7.35, 17.6))
    }
    c.strokePath()
    c.addEllipse(in: CGRect(x: 6.2, y: 2.8, width: 11.6, height: 11.6))
    c.setFillColor(.white); c.fillPath()
    // The eye, in the tile's grey at that height.
    c.setFillColor(grey(0.2).cgColor); c.fillEllipse(in: CGRect(x: 9.8, y: 6.4, width: 4.4, height: 4.4))
    return rep
}

let set = FileManager.default.temporaryDirectory.appending(path: "AppIcon.iconset")
try? FileManager.default.removeItem(at: set)
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        try draw(points * scale).representation(using: .png, properties: [:])!
            .write(to: set.appending(path: "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
    }
}
let out = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "AppIcon.icns")
let util = try Process.run(URL(filePath: "/usr/bin/iconutil"), arguments: ["-c", "icns", set.path, "-o", out.path])
util.waitUntilExit()
exit(util.terminationStatus)
