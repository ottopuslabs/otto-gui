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

    // As in OttoMark: upright around the head's centre, then turned and fitted into 24 units.
    // Where pixels are few: larger on the tile, three arms instead of four and a wider eye.
    let few = pixels <= 32
    let s: CGFloat = few ? 27 : 24
    c.translateBy(x: 512 - 12 * s, y: 512 - 12 * s); c.scaleBy(x: s, y: s)
    c.translateBy(x: few ? 16.12 : 16.65, y: few ? 7.11 : 6.66)
    let fit: CGFloat = few ? 0.2363 : 0.2176
    c.scaleBy(x: fit, y: fit); c.rotate(by: 42 * .pi / 180)
    let arms: [CGFloat] = few ? [66, 88, 66] : [70, 92, 92, 70] // how far each reaches, from the right
    let width = 48 / CGFloat(arms.count), flare: CGFloat = few ? 3 : 2, eye: CGFloat = few ? 10 : 8.5
    c.move(to: CGPoint(x: -24, y: 24.5)); c.addLine(to: CGPoint(x: -24, y: 0))
    c.addArc(center: .zero, radius: 24, startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
    c.addLine(to: CGPoint(x: 24, y: 24.5))
    for (i, length) in arms.enumerated() {
        let x = 24 - width * CGFloat(i + 1), bend = 24.5 + (length - 24.5) * 0.34
        let tip = CGPoint(x: x + width / 2 + (CGFloat(arms.count - 1) / 2 - CGFloat(i)) * flare, y: length)
        c.addQuadCurve(to: tip, control: CGPoint(x: x + width, y: bend))
        c.addQuadCurve(to: CGPoint(x: x, y: 24.5), control: CGPoint(x: x, y: bend))
    }
    c.closePath()
    c.addEllipse(in: CGRect(x: -eye, y: -eye, width: 2 * eye, height: 2 * eye)) // the eye is open: the tile shows through
    c.setFillColor(.white); c.fillPath(using: .evenOdd)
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
