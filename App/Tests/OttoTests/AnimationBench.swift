import AppKit
import OttoCore
import QuartzCore
import SwiftUI
import Testing
@testable import Otto

/// Frames of the window's animations: `OTTO_PERF_REPO=<path> swift test -c release --filter AnimationBench`.
/// Skipped without it. Drives the real window (RepoView), which has to be on screen: covered or on a
/// locked screen it gets no frames. A frame is late when the main thread took more than one and a half of
/// the display's intervals to get to the next one; that is what is seen as a stutter.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["OTTO_PERF_REPO"] != nil), .serialized)
struct AnimationBench {
    let path = ProcessInfo.processInfo.environment["OTTO_PERF_REPO"] ?? ""
    /// Only the scenarios whose name contains it; with OTTO_PERF_LOOP=<seconds> they repeat, for `sample`.
    let only = ProcessInfo.processInfo.environment["OTTO_PERF_ONLY"] ?? ""
    let loop = ProcessInfo.processInfo.environment["OTTO_PERF_LOOP"].flatMap(Double.init) ?? 0

    /// The times the display asked for a frame, and got to ask.
    final class Frames: NSObject {
        private var link: CADisplayLink?
        private(set) var times: [CFTimeInterval] = []
        private(set) var interval: CFTimeInterval = 1.0 / 60
        /// Called on each frame, to scroll or drag in step with the display as a hand does.
        var onFrame: ((Int) -> Void)?

        func start(in window: NSWindow) {
            times = []
            link = window.displayLink(target: self, selector: #selector(tick))
            link?.add(to: .main, forMode: .common)
        }

        func stop() { link?.invalidate(); link = nil; onFrame = nil }

        @objc private func tick(_ link: CADisplayLink) {
            times.append(CACurrentMediaTime())
            interval = link.duration
            onFrame?(times.count)
        }
    }

    static func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }

    /// Runs `action` `runs` times and prints the frames of the `seconds` after each.
    func measure(_ name: String, in window: NSWindow, runs: Int = 10, seconds: Double = 0.45, each: ((Int) -> Void)? = nil, _ action: (Int) -> Void) async {
        guard only.isEmpty || name.contains(only) else { return }
        action(0); try? await Task.sleep(for: .seconds(0.6)) // the first time builds what later ones have
        action(1); try? await Task.sleep(for: .seconds(0.6))
        var gaps: [Double] = [], worst: [Double] = [], cpu = 0.0, late = 0, lost = 0.0, interval = 0.0
        let end = CACurrentMediaTime() + loop
        var run = 0, moved = false
        while run < runs || CACurrentMediaTime() < end {
            let before = geometry(window)
            let frames = Frames()
            frames.onFrame = each
            frames.start(in: window)
            try? await Task.sleep(for: .seconds(0.05))
            let c = Self.cpu()
            action(run)
            try? await Task.sleep(for: .seconds(seconds))
            cpu += Self.cpu() - c
            frames.stop()
            interval = frames.interval
            moved = moved || geometry(window) != before
            let g = zip(frames.times.dropFirst(), frames.times).map { ($0 - $1) * 1000 }
            gaps += g
            worst.append(g.max() ?? 0)
            late += g.filter { $0 > interval * 1500 }.count
            lost += g.reduce(0) { $0 + max(0, $1 - interval * 1000) }
            run += 1
            try? await Task.sleep(for: .seconds(0.25))
        }
        gaps.sort(); worst.sort()
        if !moved, !name.hasSuffix("idle") { print("ANIM | \(name) | NO EFFECT: nothing in the window moved") }
        guard !gaps.isEmpty else { print("ANIM | \(name) | no frames: the window isn't visible"); return }
        print(String(format: "ANIM | %@ | %.0f Hz | frames %d | late %d (%.1f%%) | p95 %.1f ms | worst, median run %.1f ms, any %.1f ms | hitch %.0f ms/s | main CPU %.1f ms per run",
                     name, 1 / interval, gaps.count, late, 100 * Double(late) / Double(gaps.count), gaps[gaps.count * 95 / 100],
                     worst[worst.count / 2], worst.last!, lost / (Double(run) * seconds), cpu / Double(run)))
        fflush(stdout)
    }

    func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }

    /// Where the lists and panes are, how far scrolled and how long: what every scenario but idle changes.
    func geometry(_ window: NSWindow) -> [String] {
        descendants(window.contentView!).compactMap { $0 as? NSScrollView }.map {
            "\($0.convert($0.bounds, to: nil)) \($0.contentView.bounds.origin) \(($0.documentView as? NSTableView)?.numberOfRows ?? 0)"
        }
    }

    func press(_ window: NSWindow, _ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: window.windowNumber, context: nil, characters: characters,
                                     charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
        _ = window.performKeyEquivalent(with: event)
    }

    /// Presses the button in a row as VoiceOver does. (A mouse event would end the runner's main loop, and the process.)
    func press(_ table: NSTableView, row: Int) {
        guard row < table.numberOfRows, let view = table.rowView(atRow: row, makeIfNecessary: false) else { return }
        _ = (view.accessibilityChildren()?.first as? NSObject)?.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
    }

    @Test func animations() async throws {
        let defaults = UserDefaults.standard // the test runner's own, not Otto's
        for layout in ["stacked", "columns"] {
            defaults.set(layout, forKey: "windowLayout")
            defaults.set(300.0, forKey: "historyHeight")
            let model = RepoModel()
            model.pinStore = UserDefaults(suiteName: "otto.bench")!
            // The sidebar as in a repository seen for the first time, not as the last run left it.
            model.pinStore.removeObject(forKey: "pinnedBranches")
            defaults.removeObject(forKey: "closedFolders")
            let window = NSWindow(contentRect: CGRect(x: 60, y: 60, width: 1400, height: 880), styleMask: [.titled, .resizable, .closable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: RepoView(path: path, model: model))
            window.level = .floating
            window.orderFrontRegardless()
            defer { window.close() }
            let end = ContinuousClock.now + .seconds(30)
            while model.log.isEmpty || model.branches.isEmpty, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
            #expect(!model.log.isEmpty)
            try? await Task.sleep(for: .seconds(2))
            print("ANIM | \(layout): \(model.log.count) commits, \(model.branches.count) branches, \(model.rows.count) changed files, visible: \(window.occlusionState.contains(.visible))")
            fflush(stdout) // `sample` starts on this line

            // A commit with a real diff, so that the pane below has work to do.
            if let id = model.log.dropFirst(5).first?.id { model.history = .commit(id) }
            try? await Task.sleep(for: .seconds(1))

            await measure("\(layout): idle", in: window) { _ in }
            if layout == "stacked" {
                await measure("stacked: history shrinks and grows", in: window) { model.reading = $0 % 2 == 0 }
                model.reading = false
            }
            await measure("\(layout): history hidden and back", in: window, seconds: 0.6) { _ in press(window, "\r", 36, [.command, .option]) }
            await measure("\(layout): sidebar hidden and back", in: window, seconds: 0.6) { _ in
                // Straight to the controller: the test runner has no key window whose responders would pass it on.
                let split = descendants(window.contentView!).lazy.compactMap { ($0 as? NSSplitView)?.delegate as? NSSplitViewController }.first
                split?.toggleSidebar(nil)
            }
            if let branch = model.branches.first(where: { !$0.isHead && $0.name.contains("/") }) ?? model.branches.last {
                await measure("\(layout): branch pinned and back", in: window, seconds: 0.6) { _ in withAnimation { model.togglePin(Pins.key(branch)) } }
            }
            let size = layout == "stacked" ? "historyHeight" : "historyWidth"
            await measure("\(layout): history dragged larger and smaller", in: window, runs: 5, seconds: 1,
                          each: { defaults.set(340 + 90 * sin(Double($0) / 10), forKey: size) }) { _ in }
            let frame = window.frame
            await measure("\(layout): window resized", in: window, runs: 5, seconds: 1, each: { n in
                window.setFrame(CGRect(x: frame.minX, y: frame.minY, width: frame.width - 100 + 100 * cos(Double(n) / 10), height: frame.height), display: true)
            }) { _ in }
            window.setFrame(frame, display: true)
            // Every table and list, scrolled as by a fast flick.
            for view in descendants(window.contentView!) {
                guard let scroll = view as? NSScrollView, let table = scroll.documentView as? NSTableView, table.bounds.height > scroll.bounds.height + 200 else { continue }
                let top = table.bounds.height - scroll.contentView.bounds.height
                await measure("\(layout): scroll \(type(of: table)) of \(table.numberOfRows) rows", in: window, runs: 5, seconds: 1, each: { n in
                    let there = CGFloat(n * 40).truncatingRemainder(dividingBy: top * 2)
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: there > top ? 2 * top - there : there))
                    scroll.reflectScrolledClipView(scroll.contentView)
                }) { _ in }
            }
            // The sidebar's folders: Local, then the first folder in it (row 0 is a gap, 2 a branch outside folders).
            // Last, as SwiftUI makes what VoiceOver reads from here on, which is work of its own.
            if layout == "columns", let list = descendants(window.contentView!).compactMap({ $0 as? NSOutlineView }).max(by: { $0.numberOfRows < $1.numberOfRows }) {
                NSApp.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
                list.scrollRowToVisible(0)
                try? await Task.sleep(for: .seconds(1))
                print("ANIM | sidebar: \(list.numberOfRows) rows before the folders")
                for (name, row) in [("Local", 1), ("a folder", 3)] {
                    await measure("\(name) in the sidebar closed and opened", in: window, seconds: 0.6) { _ in press(list, row: row) }
                }
            }
        }
    }
}
