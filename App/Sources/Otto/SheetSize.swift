import AppKit
import SwiftUI

extension View {
    /// Lets the user drag the edges of the sheet this view fills. It opens again at the size it was left at.
    func resizableSheet(_ name: String, smallest: CGSize, ideal: CGSize) -> some View {
        modifier(ResizableSheet(name: name, smallest: smallest, ideal: ideal))
    }
}

private struct ResizableSheet: ViewModifier {
    let name: String
    let smallest: CGSize
    /// Read once, when the sheet opens: changed while it is open, SwiftUI would resize the sheet under the pointer.
    @State private var size: CGSize

    init(name: String, smallest: CGSize, ideal: CGSize) {
        (self.name, self.smallest) = (name, smallest)
        _size = State(initialValue: SheetSize.opening(SheetSize.saved(name) ?? ideal, smallest: smallest, screen: NSScreen.main?.visibleFrame.size))
    }

    func body(content: Content) -> some View {
        content
            .frame(minWidth: smallest.width, idealWidth: size.width, maxWidth: .infinity,
                   minHeight: smallest.height, idealHeight: size.height, maxHeight: .infinity)
            .background { SheetEdges(name: name, smallest: smallest) }
            .modifier(OpensAtIdealSize())
    }
}

/// From macOS 15 on a sheet opens as narrow as its content can be, whatever its ideal width is, and its window
/// loses its smallest size.
private struct OpensAtIdealSize: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15, *) { content.presentationSizing(.fitted) } else { content }
    }
}

enum SheetSize {
    static func key(_ name: String) -> String { "sheetSize.\(name)" }

    static func saved(_ name: String) -> CGSize? {
        guard let both = UserDefaults.standard.array(forKey: key(name)) as? [Double], both.count == 2 else { return nil }
        return CGSize(width: both[0], height: both[1])
    }

    static func save(_ size: CGSize, as name: String) {
        UserDefaults.standard.set([Double(size.width), Double(size.height)], forKey: key(name))
    }

    /// A size kept from a larger screen must not put the buttons out of reach on this one.
    static func opening(_ size: CGSize, smallest: CGSize, screen: CGSize?) -> CGSize {
        let most = screen ?? size
        return CGSize(width: max(smallest.width, min(size.width, most.width)), height: max(smallest.height, min(size.height, most.height)))
    }
}

/// SwiftUI gives a sheet's window no edges to drag.
private struct SheetEdges: NSViewRepresentable {
    let name: String
    let smallest: CGSize

    final class Probe: NSView {
        var name = ""
        var smallest = CGSize.zero

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            window.styleMask.insert(.resizable)
            window.contentMinSize = smallest
            NotificationCenter.default.addObserver(self, selector: #selector(resized), name: NSWindow.didEndLiveResizeNotification, object: window)
        }

        @objc private func resized() {
            guard let size = window?.contentView?.frame.size else { return }
            SheetSize.save(size, as: name)
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        (probe.name, probe.smallest) = (name, smallest)
        return probe
    }

    func updateNSView(_ view: Probe, context: Context) {}
}
