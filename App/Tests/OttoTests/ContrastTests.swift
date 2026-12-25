import AppKit
import Testing
@testable import Otto

/// NSColor.ink(on:) promises 3:1, WCAG's floor for bold and large text, on every fill the app draws text on.
struct ContrastTests {
    static let appearances: [NSAppearance.Name] = [.aqua, .darkAqua]

    /// WCAG relative luminance of an opaque colour.
    static func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    /// Text on fill as it looks: a see-through fill over a panel, as ink(on:) judges it.
    static func contrast(_ fill: NSColor, text: NSColor? = nil, _ appearance: NSAppearance.Name) -> Double {
        var out = 0.0
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
            let f = fill.usingColorSpace(.sRGB)!, t = (text ?? .ink(on: fill)).usingColorSpace(.sRGB)!
            let panel = appearance == .darkAqua ? NSColor.panelWhite.dark : NSColor.panelWhite.light
            func over(_ v: CGFloat) -> Double { Double(v * f.alphaComponent) + panel * Double(1 - f.alphaComponent) }
            let back = luminance(over(f.redComponent), over(f.greenComponent), over(f.blueComponent))
            let text = luminance(Double(t.redComponent), Double(t.greenComponent), Double(t.blueComponent))
            out = (max(back, text) + 0.05) / (min(back, text) + 0.05)
        }
        return out
    }

    static let fills: [(String, NSColor)] = [
        ("blue", NSColor.Fill.blue), ("orange", NSColor.Fill.orange), ("pink", NSColor.Fill.pink), ("purple", NSColor.Fill.purple),
        ("teal", NSColor.Fill.teal), ("brown", NSColor.Fill.brown), ("indigo", NSColor.Fill.indigo), ("green", NSColor.Fill.green),
        ("red", NSColor.Fill.red), ("yellow", NSColor.Fill.yellow), ("overflow chip", .quaternaryLabelColor),
    ]

    @Test(arguments: appearances) func fillsAreReadable(_ appearance: NSAppearance.Name) {
        for (name, fill) in Self.fills { #expect(Self.contrast(fill, appearance) >= 3, "\(name) \(appearance.rawValue)") }
    }

    @Test(arguments: appearances) func lanesAreReadable(_ appearance: NSAppearance.Name) {
        for i in 0..<15 as Range<UInt32> { #expect(Self.contrast(.lane(i), appearance) >= 3, "lane \(i)") }
    }

    @Test(arguments: appearances) func chipsAreReadable(_ appearance: NSAppearance.Name) {
        for kind in [RefGlyph.Kind.head, .local, .remote, .tag] {
            for i in 0..<7 as Range<UInt32> {
                let chip = NSColor.chip(kind, lane: i)
                #expect(Self.contrast(chip.fill, text: chip.text, appearance) >= 3, "\(kind) lane \(i)")
            }
        }
    }

    /// Text and filled buttons are softer than black on white, yet stay well above WCAG's 4.5:1 for body text.
    @Test(arguments: appearances) func softInkIsReadable(_ appearance: NSAppearance.Name) {
        #expect(Self.contrast(.ottoPaper, text: .ottoText, appearance) >= 7)
        #expect(Self.contrast(.ottoAccent, text: .ottoOnAccent, appearance) >= 7)
    }

    /// Monochrome without glare: nothing large is pure white.
    @Test(arguments: appearances) func nothingLargeIsPureWhite(_ appearance: NSAppearance.Name) {
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
            for color in [NSColor.ottoPaper, .ottoPanel, .ottoCanvas, .ottoAccent, .ottoText] {
                #expect(color.usingColorSpace(.sRGB)!.redComponent < 0.97)
            }
        }
    }

    /// The calculation itself, against known values: white on black is 21:1, black on white too.
    @Test func contrastRatioIsWCAG() {
        #expect(abs(Self.contrast(.black, .aqua) - 21) < 0.01)
        #expect(abs(Self.contrast(.white, .darkAqua) - 21) < 0.01)
    }
}
