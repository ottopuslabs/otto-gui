import AppKit
import SwiftUI
import Testing
@testable import Otto

/// The list under a toolbar button stays right under it, and its first row in sight, as folders in it open and close.
@MainActor @Suite(.serialized) struct DropdownTests {
    @Observable final class Rows { var count = 14 }

    /// Built as the branch list: a field, rows, and what it remembers only once it appears.
    struct List: View {
        let rows: Rows
        @State private var count = 14
        var body: some View {
            VStack(spacing: 0) {
                TextField("", text: .constant("")).frame(height: 40)
                Color.clear.frame(height: CGFloat(count) * 28)
            }
            .frame(width: 300)
            .onAppear { count = rows.count }
            .onChange(of: rows.count) { withAnimation(.easeOut(duration: 0.15)) { count = rows.count } }
        }
    }

    private static func field(in view: NSView) -> NSView? {
        view is NSTextField ? view : view.subviews.lazy.compactMap { field(in: $0) }.first
    }

    @Test func theListKeepsItsPlaceAndItsTop() async throws {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 800, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let dropdown = Dropdown(), rows = Rows()
        dropdown.anchor.frame = NSRect(x: 40, y: 640, width: 80, height: 30)
        window.contentView?.addSubview(dropdown.anchor)
        window.orderBack(nil)
        let button = window.convertToScreen(dropdown.anchor.convert(dropdown.anchor.bounds, to: nil))

        rows.count = 11 // fewer than it is measured with
        dropdown.toggle { List(rows: rows) }
        defer { dropdown.close() }
        let panel = try #require(window.childWindows?.first)
        try await Task.sleep(for: .milliseconds(300))
        let top = try #require(panel.contentView.flatMap(Self.field))
        /// From the panel's top edge to the field's middle.
        func depth() -> CGFloat { panel.frame.height - top.convert(top.bounds, to: nil).midY }
        let still = depth()
        #expect(abs(still - 20) < 1)

        for count in [11, 14, 3, 12, 4] {
            rows.count = count
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(20))
                #expect(abs(depth() - still) < 1, "the field moved, on the way to \(count) rows")
            }
            try await Task.sleep(for: .milliseconds(200))
            #expect(panel.frame.height == CGFloat(count * 28 + 40))
            #expect(button.minY - panel.frame.maxY == 6)
        }
    }
}
