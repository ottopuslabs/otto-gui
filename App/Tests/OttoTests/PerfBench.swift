import AppKit
import Foundation
import OttoCore
import SwiftUI
import Testing
@testable import Otto

/// Main-thread cost of UI actions on a large repository: `OTTO_PERF_REPO=<path> swift test --filter PerfBench`.
/// Skipped without it. Prints main-thread CPU ms per action (what stutters), not wall time.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["OTTO_PERF_REPO"] != nil), .serialized)
struct PerfBench {
    let path = ProcessInfo.processInfo.environment["OTTO_PERF_REPO"] ?? ""

    static func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }

    /// Main-thread CPU spent by `action` and everything it set off within `settle` seconds.
    func measure(_ label: String, settle: Double = 0.6, _ action: () -> Void) async {
        let t0 = Self.cpu(), w0 = ContinuousClock.now
        action()
        let t1 = Self.cpu()
        try? await Task.sleep(for: .seconds(settle))
        let t2 = Self.cpu()
        print(String(format: "PERF | %@ | sync %.1f ms | main CPU incl. follow-up %.1f ms | wall %@", label, t1 - t0, t2 - t0, "\(ContinuousClock.now - w0)"))
    }

    func until(_ seconds: Double = 30, _ condition: () -> Bool) async -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            if ContinuousClock.now > end { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    func host<V: View>(_ view: V, _ size: CGSize) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderBack(nil)
        return window
    }

    @Test func actions() async throws {
        let model = RepoModel()
        await measure("open", settle: 3) { #expect(model.open(path, remember: false) == nil) }
        #expect(await until { !model.log.isEmpty && !model.branches.isEmpty && !model.rows.isEmpty })
        print("PERF | repo: \(model.log.count) rows, \(model.branches.count) branches, \(model.tags.count) tags, \(model.rows.count) changed files")

        let views = [
            host(Sidebar(model: model, newBranch: { _ in }), CGSize(width: 260, height: 900)),
            host(DetailPane(model: model), CGSize(width: 1000, height: 600)),
            host(LogView(rows: model.log, uncommitted: model.rows.count, selection: model.history, loadMore: {},
                         tags: Set(model.tags.map(\.name)), remotes: Set(model.branches.filter(\.remote).map(\.name)), select: { _ in }),
                 CGSize(width: 1000, height: 400)),
        ]
        defer { views.forEach { $0.close() } }
        try? await Task.sleep(for: .seconds(2))

        await measure("idle 1 s", settle: 1) {}
        await measure("refresh, nothing changed", settle: 1) { model.refresh() }
        await measure("refreshStatus, nothing changed", settle: 1) { model.refreshStatus() }
        let file = URL(fileURLWithPath: path).appending(path: "zz-untracked/f1.txt")
        await measure("watcher: one file written", settle: 1.5) { try? "x\(Date())\n".write(to: file, atomically: false, encoding: .utf8) }

        // History ↑/↓: 20 commits.
        let commits = model.log.prefix(21).map(\.id)
        await measure("history: 20 commits selected, 60 ms apart", settle: 0.1) {}
        let a = Self.cpu()
        for id in commits.dropFirst() {
            model.history = .commit(id)
            try? await Task.sleep(for: .milliseconds(60))
        }
        try? await Task.sleep(for: .milliseconds(500))
        print(String(format: "PERF | history ↓ ×20 | main CPU %.1f ms (%.1f per step)", Self.cpu() - a, (Self.cpu() - a) / 20))
        await measure("back to uncommitted", settle: 1) { model.history = .uncommitted }

        // Files ↑/↓ in the working tree.
        let listed = model.listed.prefix(21)
        let b = Self.cpu()
        for row in listed { model.selected = row; try? await Task.sleep(for: .milliseconds(60)) }
        try? await Task.sleep(for: .milliseconds(500))
        print(String(format: "PERF | files ↓ ×20 | main CPU %.1f ms", Self.cpu() - b))

        if let big = model.rows.first(where: { $0.path == "README.md" }) {
            await measure("select README.md (20,000-line diff)", settle: 1.5) { model.selected = big }
            await measure("refresh with the big diff open", settle: 1.5) { model.refresh() }
        }

        // Typing in the commit box: each keystroke writes the draft.
        let c = Self.cpu()
        var text = ""
        for ch in "Fix the stutter in large repositories" {
            text.append(ch)
            model.drafts[model.path] = (text, ""); model.suggested += 1 // as an agent answer: the box adopts it
            try? await Task.sleep(for: .milliseconds(30))
        }
        try? await Task.sleep(for: .milliseconds(300))
        print(String(format: "PERF | typing 37 keys | main CPU %.1f ms", Self.cpu() - c))

        // Toolbar search typing: filters the sidebar and searches history.
        let d = Self.cpu()
        for q in ["t", "to", "top", "topi", "topic"] { model.query = q; try? await Task.sleep(for: .milliseconds(80)) }
        try? await Task.sleep(for: .milliseconds(800))
        print(String(format: "PERF | search typing 5 keys | main CPU %.1f ms", Self.cpu() - d))
        model.query = ""
        try? await Task.sleep(for: .milliseconds(500))
    }

    /// For `sample`: OTTO_PERF_PROFILE=history|files|typing loops that action for 10 s.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OTTO_PERF_PROFILE"] != nil)) func profile() async throws {
        let what = ProcessInfo.processInfo.environment["OTTO_PERF_PROFILE"] ?? ""
        let model = RepoModel()
        model.open(path, remember: false)
        #expect(await until { !model.log.isEmpty && !model.branches.isEmpty && !model.rows.isEmpty })
        let views = [
            host(Sidebar(model: model, newBranch: { _ in }), CGSize(width: 260, height: 900)),
            host(DetailPane(model: model), CGSize(width: 1000, height: 600)),
        ]
        defer { views.forEach { $0.close() } }
        try? await Task.sleep(for: .seconds(2))
        print("PERF | profiling \(what) in pid \(getpid())"); fflush(stdout)
        let end = ContinuousClock.now + .seconds(12)
        var i = 0
        let listed = model.listed, commits = model.log.map(\.id)
        while ContinuousClock.now < end {
            i += 1
            switch what {
            case "history": model.history = .commit(commits[i % 100])
            case "files": model.selected = listed[i % 100]
            default: model.drafts[model.path] = (String(repeating: "x", count: i % 60), ""); model.suggested += 1
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    @Test func pieces() async throws {
        let repo = try RepoHandle.open(path: path)
        let branches = try repo.branches(), tags = try repo.tags()
        func time(_ label: String, runs: Int = 20, _ f: () -> Void) {
            f()
            let t = (0..<runs).map { _ in let s = Self.cpu(); f(); return Self.cpu() - s }.sorted()
            print(String(format: "PERF | %@ | median %.2f ms", label, t[t.count / 2]))
        }
        time("BranchTree, no filter") { _ = BranchTree(.init(branches: branches, tags: tags)) }
        time("BranchTree, filter \"topic\"") { _ = BranchTree(.init(branches: branches, tags: tags, filters: ["", "topic"])) }
        time("BranchTree.Input ==, same arrays") {
            _ = BranchTree.Input(branches: branches, tags: tags) == BranchTree.Input(branches: branches, tags: tags)
        }
        let copy = try repo.branches(), tagCopy = try repo.tags()
        time("BranchTree.Input ==, equal arrays read again") {
            _ = BranchTree.Input(branches: branches, tags: tags) == BranchTree.Input(branches: copy, tags: tagCopy)
        }
        let rows = try repo.status()
        if let big = rows.first(where: { $0.path == "README.md" }) {
            let diff = try repo.diffFile(row: big)
            let again = try repo.diffFile(row: big)
            time("FileDiff ==, 20,000 lines read twice") { _ = diff == again }
            let c = DiffTable.Coordinator()
            c.diff = diff
            time("DiffTable rebuild, 20,000 lines") { c.rebuild() }
            time("DiffView header counts, 20,000 lines") {
                let lines = diff.hunks.flatMap(\.lines)
                _ = (lines.filter { $0.kind == .added }.count, lines.filter { $0.kind == .removed }.count)
                _ = Set(diff.hunks.flatMap { $0.lines.map(\.kind) })
            }
        }
        let log = try repo.log(skip: 0, limit: 5000, scope: .all)
        let logAgain = try repo.log(skip: 0, limit: 5000, scope: .all)
        time("[LogRow] ==, 5,000 rows read twice") { _ = log == logAgain }
        time("LogView tags/remotes sets") {
            _ = (Set(tags.map(\.name)), Set(branches.filter(\.remote).map(\.name)))
        }
    }

    /// Does reading the repository make the watcher fire (a refresh that sets off the next one)?
    @Test func readsDontWakeTheWatcher() async throws {
        final class Count: RepoObserver, @unchecked Sendable {
            var events: [ChangeEvent] = []
            let lock = NSLock()
            func onChange(event: ChangeEvent) { lock.withLock { events.append(event) } }
        }
        let repo = try RepoHandle.open(path: path)
        let count = Count()
        try repo.watch(observer: count)
        try? await Task.sleep(for: .seconds(1))
        count.lock.withLock { count.events = [] }
        for _ in 0..<3 {
            _ = try repo.status(); _ = try repo.branches(); _ = try repo.stashes(); _ = try repo.worktrees()
            _ = try repo.aiEnabled(); _ = try repo.tags(); _ = try repo.checkpoints(); _ = repo.undoLabel()
            _ = try repo.operationState(); _ = try repo.headName(); _ = try repo.refsVersion()
            _ = try repo.log(skip: 0, limit: 500, scope: .all)
            try? await Task.sleep(for: .milliseconds(400))
        }
        print("PERF | watcher events from 3 rounds of reads: \(count.lock.withLock { count.events })")
    }
}
