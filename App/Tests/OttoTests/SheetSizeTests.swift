import AppKit
import SwiftUI
import Testing
@testable import Otto

@MainActor struct SheetSizeTests {
    private let smallest = CGSize(width: 720, height: 480)

    @Test func opensNoLargerThanTheScreenAndNoSmallerThanItCanBe() {
        let screen = CGSize(width: 1400, height: 850)
        #expect(SheetSize.opening(CGSize(width: 1200, height: 700), smallest: smallest, screen: screen) == CGSize(width: 1200, height: 700))
        #expect(SheetSize.opening(CGSize(width: 2400, height: 1300), smallest: smallest, screen: screen) == screen)
        #expect(SheetSize.opening(CGSize(width: 10, height: 10), smallest: smallest, screen: screen) == smallest)
    }

    @Test func itsWindowCanBeDraggedAndTheSizeIsKept() throws {
        let name = "test-\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: SheetSize.key(name)) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: Color.clear.resizableSheet(name, smallest: smallest, ideal: CGSize(width: 800, height: 500)))
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(window.styleMask.contains(.resizable))
        #expect(SheetSize.saved(name) == nil)

        window.setContentSize(NSSize(width: 900, height: 600))
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
        #expect(SheetSize.saved(name) == CGSize(width: 900, height: 600))
    }
}
