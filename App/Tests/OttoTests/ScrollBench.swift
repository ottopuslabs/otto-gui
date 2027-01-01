import AppKit
import OttoCore
import SwiftUI
import Testing
@testable import Otto

/// Frames dropped while scrolling the history and a long diff, and memory over many commits:
/// `OTTO_PERF_REPO=<path> swift test -c release --filter ScrollBench`. Skipped without it; the window has to be
/// on screen, as for AnimationBench. OTTO_PERF_ONLY=<part of a name> and OTTO_PERF_LOOP=<seconds> as there.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["OTTO_PERF_REPO"] != nil), .serialized)
struct ScrollBench {
    let path = ProcessInfo.processInfo.environment["OTTO_PERF_REPO"] ?? ""
    let only = ProcessInfo.processInfo.environment["OTTO_PERF_ONLY"] ?? ""
    let seconds = ProcessInfo.processInfo.environment["OTTO_PERF_LOOP"].flatMap(Double.init) ?? 4

    func window(_ view: some View) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 60, y: 60, width: 1400, height: 880), styleMask: [.titled, .resizable, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.level = .floating
        window.orderFrontRegardless()
        return window
    }

    func tables(_ view: NSView) -> [NSTableView] { view.subviews.flatMap { [$0 as? NSTableView].compactMap { $0 } + tables($0) } }

    /// Scrolls on and on, so that every row is a new one, and turns at the ends.
    func scroll(_ name: String, _ table: NSTableView, in window: NSWindow) async {
        guard let scroll = table.enclosingScrollView else { return }
        // Points per frame: reading along, and a strong flick.
        for (speed, step) in [("slow", 12.0), ("fast", 120.0)] where only.isEmpty || "\(name) \(speed)".contains(only) {
            scroll.contentView.scroll(to: .zero)
            try? await Task.sleep(for: .seconds(0.5))
            let frames = AnimationBench.Frames()
            var y = 0.0, direction = 1.0, work: [Double] = []
            frames.onFrame = { _ in
                let t = CACurrentMediaTime()
                let end = Double(table.bounds.height - scroll.contentView.bounds.height)
                y += step * direction
                if y > end || y < 0 { direction = -direction; y = min(max(y, 0), end) }
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                window.displayIfNeeded()
                work.append((CACurrentMediaTime() - t) * 1000)
            }
            let cpu = AnimationBench.cpu()
            frames.start(in: window)
            try? await Task.sleep(for: .seconds(seconds))
            frames.stop()
            let used = AnimationBench.cpu() - cpu
            let interval = frames.interval * 1000
            let gaps = zip(frames.times.dropFirst(), frames.times).map { ($0 - $1) * 1000 }.sorted()
            guard !gaps.isEmpty else { print("SCROLL | \(name) \(speed) | no frames: the window isn't visible"); continue }
            work.sort()
            let late = gaps.filter { $0 > interval * 1.5 }.count
            print(String(format: "SCROLL | %@ %@ | %.0f Hz | frames %d | late %d (%.1f%%) | worst %.1f ms | work per frame median %.1f p95 %.1f max %.1f ms | main CPU %.0f%% | %.0f pt",
                         name, speed, 1000 / interval, gaps.count, late, 100 * Double(late) / Double(gaps.count), gaps.last!,
                         work[work.count / 2], work[work.count * 95 / 100], work.last!, used / seconds / 10, y))
            fflush(stdout)
        }
    }

    @Test func history() async throws {
        let defaults = UserDefaults.standard // the test runner's own, not Otto's
        for layout in ["stacked", "columns"] where only.isEmpty || only.contains("history") {
            defaults.set(layout, forKey: "windowLayout")
            defaults.set(500.0, forKey: "historyHeight")
            let model = RepoModel()
            let window = window(RepoView(path: path, model: model))
            defer { window.close() }
            let end = ContinuousClock.now + .seconds(30)
            while model.log.isEmpty || model.branches.isEmpty, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
            try? await Task.sleep(for: .seconds(2))
            guard let table = tables(window.contentView!).first(where: { $0.delegate is LogView.Coordinator }) else { Issue.record("no history"); continue }
            await scroll("history \(layout)", table, in: window)
            print("SCROLL | history \(layout): \(model.log.count) commits loaded at the end")
        }
    }

    /// 20,000 lines of real code, every sixth one changed.
    func long() throws -> FileDiff {
        var code: [String] = []
        let files = try FileManager.default.contentsOfDirectory(atPath: path).filter { $0.hasSuffix(".c") }.sorted()
        for file in files where code.count < 20_000 {
            code += (try? String(contentsOfFile: "\(path)/\(file)", encoding: .utf8))?.components(separatedBy: "\n") ?? []
        }
        var lines: [DiffLine] = [], old: UInt32 = 0, new: UInt32 = 0
        for (i, text) in code.prefix(20_000).enumerated() {
            if i % 6 == 0 {
                old += 1
                lines.append(DiffLine(kind: .removed, oldLine: old, newLine: nil, text: text, noEol: false, crlf: false, spans: []))
                new += 1
                lines.append(DiffLine(kind: .added, oldLine: nil, newLine: new, text: text + " /* changed */", noEol: false, crlf: false, spans: [Span(start: UInt32(text.utf8.count), len: 14)]))
            } else {
                (old, new) = (old + 1, new + 1)
                // Every tenth line longer than the pane, for wrapping.
                lines.append(DiffLine(kind: .context, oldLine: old, newLine: new, text: i % 10 == 1 ? String(repeating: text + " ", count: 6) : text, noEol: false, crlf: false, spans: []))
            }
        }
        let hunks = stride(from: 0, to: lines.count, by: 210).map { start in
            let part = Array(lines[start..<min(start + 210, lines.count)])
            var split: [SplitRow] = []
            for (i, line) in part.enumerated() {
                switch line.kind {
                case .removed: split.append(SplitRow(left: UInt32(i), right: i + 1 < part.count ? UInt32(i + 1) : nil)) // the added one follows
                case .added: if i == 0 { split.append(SplitRow(left: nil, right: 0)) }
                case .context: split.append(SplitRow(left: UInt32(i), right: UInt32(i)))
                }
            }
            return Hunk(header: "@@ -1,1 +1,1 @@", lines: part, split: split)
        }
        return FileDiff(binary: false, truncated: false, hunks: hunks)
    }

    @Test func diff() async throws {
        let diff = try long()
        let defaults = UserDefaults.standard
        for layout in ["unified", "split"] {
            for wrap in [false, true] {
                for file in ["plain.txt", "colours.c"] {
                    let name = "diff \(layout)\(wrap ? " wrapped" : "") \(file)"
                    guard only.isEmpty || name.contains(only) || only.hasPrefix(name) else { continue }
                    defaults.set(layout, forKey: "diffLayout")
                    defaults.set(wrap, forKey: "diffWrap")
                    let t = CACurrentMediaTime()
                    let window = window(DiffView(diff: diff, path: file, row: nil, id: name, steps: DiffSteps(), onHunk: { _, _, _ in }, step: { _ in }))
                    window.contentView?.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    print(String(format: "SCROLL | %@ opens in %.0f ms", name, (CACurrentMediaTime() - t) * 1000))
                    defer { window.close() }
                    try? await Task.sleep(for: .seconds(1))
                    guard let table = tables(window.contentView!).first else { Issue.record("no diff"); continue }
                    await scroll(name, table, in: window)
                }
            }
        }
    }

    /// The process's memory as Activity Monitor shows it.
    static func memory() -> Double {
        var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// An hour's use in a few minutes: OTTO_PERF_MEMORY=<rounds>, each one 50 commits looked at, a search and a refresh.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OTTO_PERF_MEMORY"] != nil)) func memory() async throws {
        let rounds = ProcessInfo.processInfo.environment["OTTO_PERF_MEMORY"].flatMap(Int.init) ?? 20
        let model = RepoModel()
        let window = window(RepoView(path: path, model: model))
        defer { window.close() }
        let end = ContinuousClock.now + .seconds(30)
        while model.log.isEmpty, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
        try? await Task.sleep(for: .seconds(3))
        print(String(format: "MEMORY | opened | %.1f MB", Self.memory()))
        let commits = model.log.map(\.id)
        for round in 1...rounds {
            for i in 0..<50 {
                // The same 200 commits again and again: what is kept for each of them doesn't count as growth.
                model.history = .commit(commits[(round * 50 + i) % min(200, commits.count)])
                try? await Task.sleep(for: .milliseconds(80))
            }
            model.query = "fix"
            try? await Task.sleep(for: .milliseconds(700))
            model.query = ""
            model.refresh()
            model.history = .uncommitted
            try? await Task.sleep(for: .milliseconds(500))
            print(String(format: "MEMORY | round %d | %.1f MB", round, Self.memory()))
            fflush(stdout)
        }
    }
}
