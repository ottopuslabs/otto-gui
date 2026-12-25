import AppKit
import OttoCore
import Testing
@testable import Otto

@MainActor @Suite struct DiffLineTests {
    @Test func drawsInStepsUnlessItWraps() {
        #expect(DiffLineView.drawn(700, wrap: false) == 768)
        #expect(DiffLineView.drawn(768, wrap: false) == 768)
        #expect(DiffLineView.drawn(700, wrap: true) == 700)
    }

    /// What is drawn always covers what shows: an animation must not uncover an empty strip.
    @Test func coversTheRow() {
        let line = DiffLine(kind: .added, oldLine: nil, newLine: 1, text: "let a = 1", noEol: false, crlf: false, spans: [])
        for content in [DiffLineView.Content.unified(line), .split(line, line), .split(nil, line)] {
            let view = DiffLineView()
            view.content = content
            for width in stride(from: 200.0, through: 1500, by: 37) {
                view.setFrameSize(NSSize(width: width, height: 21))
                let shown = view.subviews.filter { !$0.isHidden }.map(\.frame).reduce(NSRect.null) { $0.union($1) }
                #expect(shown.minX == 0 && shown.maxX >= width)
            }
        }
    }
}
