import AppKit
import SwiftUI

/// A list that opens under a toolbar button like a menu: from its left edge, without a popover's arrow, and
/// with content a menu can't have (a field, folders). A click elsewhere, Esc or another app closes it.
@MainActor final class Dropdown: NSObject, NSWindowDelegate {
    /// Behind the button, to know where it is.
    let anchor = NSView()
    private var panel: Panel?
    private var clicks: Any?

    private static let gap: CGFloat = 6
    private static let radius: CGFloat = 16

    private final class Panel: NSPanel {
        var cancel: () -> Void = {}
        override var canBecomeKey: Bool { true } // for the field; without a title bar it couldn't
        override func cancelOperation(_ sender: Any?) { cancel() }
    }

    /// Holds the content by its top edge, whatever the panel's height.
    private final class Top: NSView {
        override var isFlipped: Bool { true }
    }

    /// For the button: a second click closes.
    func toggle(_ content: () -> some View) {
        if panel == nil { open(content()) } else { close() }
    }

    func close() { close(returning: true) }

    private func open(_ content: some View) {
        guard let window = anchor.window else { return }
        let panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        (panel.isOpaque, panel.backgroundColor, panel.hasShadow) = (false, .clear, true)
        panel.appearance = window.effectiveAppearance
        panel.cancel = { [weak self] in self?.close() }
        panel.delegate = self
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        let host = NSHostingView(rootView: content
            .fixedSize()
            .clipShape(shape)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { [weak self, weak panel] size in
                // Not at once: this is in the middle of a layout, which resizing the panel would start again.
                DispatchQueue.main.async { if let self, let panel, self.panel === panel { self.place(size) } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top))
        host.sizingOptions = [] // the panel follows the content by itself, from its top edge
        let top = Top() // the host keeps its height: resized with the panel, SwiftUI moves the content in it for a moment
        host.frame = NSRect(x: 0, y: 0, width: 0, height: window.screen?.frame.height ?? 2000)
        host.autoresizingMask = .width
        top.addSubview(host)
        panel.contentView = Self.glass(around: top)
        self.panel = panel
        place(NSHostingView(rootView: content.fixedSize()).fittingSize)
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        clicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            if let self, event.window !== self.panel, !self.overButton { self.close() }
            return event
        }
    }

    /// Light and see-through, as a popover is.
    private static func glass(around content: NSView) -> NSView {
        let rounded = NSView() // cuts off the glass's own shadow, which would end square at the window's edge
        rounded.wantsLayer = true
        rounded.layer?.cornerRadius = radius
        rounded.layer?.cornerCurve = .continuous
        rounded.layer?.masksToBounds = true
        rounded.layer?.borderWidth = 1
        rounded.layer?.borderColor = NSColor.separatorColor.cgColor
        func fill(_ view: NSView, with inner: NSView) {
            inner.autoresizingMask = [.width, .height]
            inner.frame = view.bounds
            view.addSubview(inner)
        }
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = radius
            glass.contentView = content
            fill(rounded, with: glass)
        } else {
            let glass = NSVisualEffectView()
            (glass.material, glass.state, glass.blendingMode) = (.popover, .active, .behindWindow)
            fill(glass, with: content)
            fill(rounded, with: glass)
        }
        return rounded
    }

    /// Under the button, whatever its size, and on the screen.
    private func place(_ size: CGSize) {
        guard let panel, size.width > 0, size.height > 0, let button = buttonFrame else { return }
        var origin = NSPoint(x: button.minX, y: button.minY - Self.gap - size.height)
        if let screen = anchor.window?.screen?.visibleFrame {
            origin.x = max(min(origin.x, screen.maxX - size.width - 8), screen.minX + 8)
            origin.y = max(origin.y, screen.minY + 8)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.invalidateShadow()
    }

    /// On the screen, with the glass the toolbar draws around the label.
    private var buttonFrame: NSRect? {
        guard let window = anchor.window else { return nil }
        var view: NSView = anchor
        while let around = view.superview, around.frame.width <= anchor.frame.width + 40, around.frame.height <= 60 { view = around }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }

    private var overButton: Bool { buttonFrame?.contains(NSEvent.mouseLocation) == true }

    /// Another window or app has the keyboard. Not for a click on the button, which closes by itself: closed
    /// here already, it would open again. (By the event: in a quick click the mouse button is up again by now.)
    func windowDidResignKey(_ notification: Notification) {
        if NSApp.currentEvent?.type != .leftMouseDown || !overButton { close(returning: false) }
    }

    private func close(returning: Bool) {
        guard let panel else { return }
        self.panel = nil // first: ordering it out resigns the keyboard, which comes back here
        clicks.map(NSEvent.removeMonitor)
        clicks = nil
        let window = panel.parent
        window?.removeChildWindow(panel)
        panel.orderOut(nil)
        if returning { window?.makeKey() }
    }
}

/// Puts a dropdown's anchor behind its button.
struct DropdownAnchor: NSViewRepresentable {
    let dropdown: Dropdown

    func makeNSView(context: Context) -> NSView {
        // A view of its own around it: SwiftUI may make the button again before it lets go of the old one.
        let holder = NSView()
        dropdown.anchor.frame = holder.bounds
        dropdown.anchor.autoresizingMask = [.width, .height]
        holder.addSubview(dropdown.anchor)
        return holder
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
