import AppKit
import OttoCore
import SwiftUI

/// What the user has chosen for a worktree.
struct WorktreeDraft {
    /// For a new branch; empty keeps the one it has.
    var branch = ""
    var message = ""
    /// Files that are not committed.
    var left: Set<String> = []
}

/// Something about to be done to worktrees, as they were when it was asked for: a yes is to that, and not
/// to what an agent has written since.
struct WorktreeOrder {
    /// Without a plan its folder is gone, and git only has to forget it.
    let jobs: [(worktree: WorktreeRow, plan: WorktreePlan?)]
    /// What it costs, to be agreed to first.
    let warning: String?
    /// The warning is about changes or commits, not only ignored files or a lock.
    let discards: Bool

    /// Something is committed or gets a branch, before anything is closed.
    var bringsIn: Bool { jobs.contains { $0.plan.map { !$0.paths.isEmpty || $0.branch != nil } == true } }
}

/// How it went for a worktree.
struct WorktreeResult {
    let worktree: WorktreeRow
    /// The branch its work is on.
    let branch: String?
    let committed: Bool
    let closed: Bool
}

/// Behind the worktrees sheet: what is in each worktree, what was chosen for it and how that went.
@MainActor @Observable final class WorktreeDesk {
    let model: RepoModel
    private(set) var states: [String: WorktreeState] = [:]
    private(set) var loaded = false
    var drafts: [String: WorktreeDraft] = [:]
    /// Remove the worktrees that are brought in.
    var closes = true
    private(set) var problems: [String: String] = [:]
    private(set) var results: [String: WorktreeResult] = [:]
    /// The one being brought in or closed.
    private(set) var working: WorktreeRow?
    /// Agents writing a commit message.
    private(set) var writing: [String: StopSignal] = [:]
    /// Waits for the user's yes.
    var asking: WorktreeOrder?
    private var reading = false
    private var again = false
    /// How often something was done: what was read before it is out of date.
    private var runs = 0

    init(_ model: RepoModel) { self.model = model }

    /// All but the main one, those closed here included.
    var worktrees: [WorktreeRow] {
        let open = model.worktrees.filter { !$0.isMain }
        return open + closed.filter { c in !open.contains { $0.path == c.path } }
    }

    private var closed: [WorktreeRow] { results.values.filter(\.closed).map(\.worktree).sorted { $0.path < $1.path } }

    func isClosed(_ w: WorktreeRow) -> Bool { results[w.path]?.closed == true }

    /// Reads all of them again. One read at a time; asked for meanwhile, it is one more after it.
    func read() {
        guard let repo = model.repo else { return }
        if reading { again = true; return }
        reading = true
        Task {
            repeat {
                again = false
                let before = runs
                let read = await Task.detached { () -> [(WorktreeState, Set<String>)]? in
                    // Files kept from AI start unchecked: they may be private.
                    try? repo.worktreeStates().map { ($0, Set((try? repo.keptFromAgents(paths: $0.files.map(\.path))) ?? [])) }
                }.value
                if let read, working == nil, runs == before { show(read) }
            } while again
            (reading, loaded) = (false, true)
        }
    }

    private func show(_ read: [(WorktreeState, Set<String>)]) {
        for (state, hidden) in read {
            let known = Set(states[state.path]?.files.map(\.path) ?? [])
            drafts[state.path, default: .init()].left.formUnion(hidden.subtracting(known))
            if isClosed(state) { results[state.path] = nil } // undone, or made anew
        }
        states = Dictionary(uniqueKeysWithValues: read.map { ($0.0.path, $0.0) })
    }

    private func isClosed(_ s: WorktreeState) -> Bool { results[s.path]?.closed == true }

    /// The files of `w` that would be committed.
    func chosen(_ w: WorktreeRow) -> [String] {
        let left = drafts[w.path]?.left ?? []
        return states[w.path]?.files.map(\.path).filter { !left.contains($0) } ?? []
    }

    /// The new branch asked for.
    func newBranch(_ w: WorktreeRow) -> String? {
        let name = drafts[w.path]?.branch.trimmingCharacters(in: .whitespaces) ?? ""
        return name.isEmpty ? nil : name
    }

    /// The window's own can be brought in, but not closed under it.
    func willClose(_ w: WorktreeRow) -> Bool { closes && !w.isCurrent }

    /// It has work and no branch for it.
    func needsBranch(_ w: WorktreeRow) -> Bool {
        w.branch == nil && newBranch(w) == nil && (!chosen(w).isEmpty || (states[w.path]?.loose ?? 0) > 0)
    }

    func needsMessage(_ w: WorktreeRow) -> Bool {
        !chosen(w).isEmpty && (drafts[w.path]?.message ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func canBringIn(_ list: [WorktreeRow]) -> Bool {
        // Where nothing is new the branch has it all: such a one goes along with others, or is closed.
        working == nil && list.contains { !chosen($0).isEmpty || newBranch($0) != nil } && list.allSatisfy { w in
            guard let s = states[w.path], !w.prunable, !s.busy, writing[w.path] == nil else { return false }
            return !needsBranch(w) && !needsMessage(w) && (!chosen(w).isEmpty || newBranch(w) != nil || willClose(w))
        }
    }

    func canClose(_ list: [WorktreeRow]) -> Bool {
        working == nil && !list.isEmpty && list.allSatisfy { w in
            !w.isCurrent && !isClosed(w) && (w.prunable || states[w.path].map { !$0.busy } == true)
        }
    }

    /// Commits what was chosen on the worktrees' branches, or only closes them. Asks first if that costs anything.
    func ask(_ list: [WorktreeRow], bringIn: Bool) {
        guard bringIn ? canBringIn(list) : canClose(list) else { return }
        var warnings: [String] = [], discards = false
        let jobs = list.map { w -> (worktree: WorktreeRow, plan: WorktreePlan?) in
            guard !w.prunable, let s = states[w.path] else { return (w, nil) }
            let (paths, branch, close) = (bringIn ? chosen(w) : [], bringIn ? newBranch(w) : nil, !bringIn || willClose(w))
            let taken = Set(paths)
            let lost = close ? s.files.map(\.path).filter { !taken.contains($0) } : []
            let loose = close && w.branch == nil && branch == nil ? Int(s.loose) : 0
            var lines: [String] = []
            if !lost.isEmpty { lines.append(String(localized: "Changes that are not committed go with it:") + "\n" + Self.names(lost)) }
            if loose > 0 { lines.append(String(localized: "\(loose) commits that are on no branch go with it.")) }
            if close, let lock = s.lock {
                lines.append(lock.isEmpty ? String(localized: "It is locked.") : String(localized: "It is locked: \(lock)"))
            }
            if close, !s.ignored.isEmpty {
                lines.append(String(localized: "Files git ignores go with the folder, and undo can't bring them back:") + "\n" + Self.names(s.ignored))
            }
            if !lines.isEmpty { warnings.append(((list.count > 1 ? [w.name] : []) + lines).joined(separator: "\n")) }
            let discard = !lost.isEmpty || loose > 0
            discards = discards || discard
            return (w, WorktreePlan(seen: s, branch: branch, paths: paths, message: drafts[w.path]?.message ?? "",
                                    close: close, discard: discard, unlock: close && s.lock != nil))
        }
        let order = WorktreeOrder(jobs: jobs, warning: warnings.isEmpty ? nil : warnings.joined(separator: "\n\n"), discards: discards)
        if order.warning == nil { run(order) } else { asking = order }
    }

    /// One after the other; one that fails doesn't stop the rest.
    func run(_ order: WorktreeOrder) {
        guard let repo = model.repo, working == nil, !order.jobs.isEmpty else { return }
        working = order.jobs[0].worktree
        runs += 1
        Task {
            for (w, plan) in order.jobs {
                working = w
                problems[w.path] = nil
                let (result, undo) = await Task.detached {
                    let result = Result { if let plan { try repo.bringInWorktree(plan: plan) } else { try repo.removeWorktree(path: w.path, force: false) } }
                    return (result, repo.undoLabel())
                }.value
                if model.isOpen(repo) { model.undoLabel = undo } // the page that offers ⌥⌘Z is up before the refresh is through
                switch result {
                case .success:
                    results[w.path] = WorktreeResult(worktree: w, branch: plan?.branch ?? w.branch, committed: plan?.paths.isEmpty == false,
                                                     closed: plan?.close ?? true)
                    (drafts[w.path], states[w.path]) = (nil, nil)
                case let .failure(e): problems[w.path] = e.message
                }
            }
            working = nil
            model.refresh()
            read()
        }
    }

    /// Has an agent write the message for each, from the files chosen.
    func write(_ list: [WorktreeRow]) {
        guard let repo = model.repo, let agent = model.preferredAgent, model.aiBlocker == nil else { return }
        for w in list where writing[w.path] == nil {
            let paths = chosen(w)
            guard let state = states[w.path], !paths.isEmpty else { continue }
            let stop = StopSignal()
            (writing[w.path], problems[w.path]) = (stop, nil)
            Task.detached {
                let result = Result { try repo.suggestWorktreeMessage(seen: state, paths: paths, agent: agent, stop: stop) }
                await MainActor.run {
                    guard !stop.stopped() else { return }
                    self.writing[w.path] = nil
                    switch result {
                    case let .success(text): self.drafts[w.path, default: .init()].message = text
                    case let .failure(e): self.problems[w.path] = e.message
                    }
                }
            }
        }
    }

    func stopWriting(_ list: [WorktreeRow]) {
        for w in list { writing.removeValue(forKey: w.path)?.stop() }
    }

    /// One per line, the first few.
    private static func names(_ files: [String]) -> String {
        let shown = files.count > 6 ? 5 : files.count
        let more = files.count > shown ? [String(localized: "and \(files.count - shown) more")] : []
        return (files.prefix(shown) + more).joined(separator: "\n")
    }
}

/// All worktrees and what is in them: to bring their work in as a branch and to close them.
struct WorktreesSheet: View {
    let model: RepoModel
    @State private var desk: WorktreeDesk
    @State private var picked: Set<String>
    @Environment(\.dismiss) private var dismiss

    /// Opens with `picked` selected, by path.
    init(model: RepoModel, picked: Set<String>) {
        self.model = model
        _desk = State(initialValue: WorktreeDesk(model))
        _picked = State(initialValue: picked)
    }

    var body: some View {
        let all = desk.worktrees
        let chosen = all.filter { picked.contains($0.path) }
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                List(selection: $picked) {
                    ForEach(all, id: \.path) { WorktreeLine(desk: desk, worktree: $0) }
                }
                .frame(width: 250)
                Divider()
                Group {
                    if all.isEmpty {
                        ContentUnavailableView("No other worktrees", systemImage: "folder", description: Text("New Worktree… in the toolbar's Worktrees menu adds one."))
                    } else if chosen.count > 1 {
                        WorktreeBatch(desk: desk, worktrees: chosen)
                    } else if let w = chosen.first {
                        detail(w).id(w.path)
                    } else {
                        ContentUnavailableView("Choose a worktree", systemImage: "folder", description: Text("Choose several to bring them in or close them together."))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            buttons(chosen.filter { !desk.isClosed($0) }).padding(.horizontal, 16).padding(.vertical, 12)
        }
        .frame(width: 940, height: 640)
        .interactiveDismissDisabled(desk.working != nil)
        .onAppear {
            desk.read()
            if picked.isEmpty, let first = all.first { picked = [first.path] }
        }
        .onDisappear { desk.stopWriting(all) }
        // Agents go on while this is open: closed or added elsewhere, or files written while Otto was in the back.
        .onChange(of: model.worktrees) { desk.read() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in desk.read() }
        .confirmationDialog(question, isPresented: Binding(get: { desk.asking != nil }, set: { if !$0 { desk.asking = nil } }), presenting: desk.asking) { order in
            Button(yes(order), role: .destructive) { desk.run(order) }
        } message: { order in
            Text(verbatim: [order.bringsIn ? String(localized: "The chosen files are committed on the branch first.") : "", order.warning ?? "", order.discards ? String(localized: "⌥⌘Z brings a closed worktree back with its changes.") : ""]
                .filter { !$0.isEmpty }.joined(separator: "\n\n"))
        }
    }

    private var question: Text {
        let jobs = desk.asking?.jobs ?? []
        if desk.asking?.bringsIn == true {
            return jobs.count == 1 ? Text("Bring in \(jobs[0].worktree.name) and close the worktree?") : Text("Bring in \(jobs.count) worktrees and close them?")
        }
        return jobs.count == 1 ? Text("Close the worktree \(jobs[0].worktree.name)?") : Text("Close \(jobs.count) worktrees?")
    }

    private func yes(_ order: WorktreeOrder) -> LocalizedStringKey {
        if order.bringsIn { return order.discards ? "Bring In and Discard the Rest" : "Bring In and Close" }
        if order.discards { return "Close and Discard" }
        return order.jobs.count == 1 ? "Close Worktree" : "Close Worktrees"
    }

    @ViewBuilder private func detail(_ w: WorktreeRow) -> some View {
        if desk.isClosed(w), let result = desk.results[w.path] {
            WorktreeOutcome(desk: desk, result: result)
        } else if w.prunable {
            ContentUnavailableView("Its folder is gone", systemImage: "folder.badge.questionmark",
                                   description: Text("Git still lists the worktree at \(w.place). Closing it makes git forget it; its branch stays."))
        } else if let state = desk.states[w.path] {
            WorktreeDetail(desk: desk, worktree: w, state: state)
        } else if desk.loaded, desk.working == nil {
            ContentUnavailableView("Can't be read", systemImage: "exclamationmark.triangle", description: Text(verbatim: w.place))
        } else {
            ProgressView()
        }
    }

    private func buttons(_ chosen: [WorktreeRow]) -> some View {
        HStack {
            if let w = desk.working {
                ProgressView().controlSize(.small)
                Text("Working on \(w.name)…").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(desk.working != nil)
            Button(chosen.count > 1 ? "Close Worktrees" : "Close Worktree") { desk.ask(chosen, bringIn: false) }
                .disabled(!desk.canClose(chosen))
                .help(chosen.contains(where: \.isCurrent) ? "This window shows it. Close it from another worktree's window." : "Remove the folder; the branch stays")
            Button(chosen.count > 1 ? "Bring In as Branches" : "Bring In as Branch") { desk.ask(chosen, bringIn: true) }
                .buttonStyle(.ottoProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!desk.canBringIn(chosen))
                .help(why(chosen) ?? "Commit the chosen files on the worktree's branch, which the main project then has too (⌘↩)")
        }
    }

    /// Why the button is off, when it isn't plain to see.
    private func why(_ chosen: [WorktreeRow]) -> LocalizedStringKey? {
        if chosen.contains(where: { desk.states[$0.path]?.busy == true }) { return "A merge or rebase is under way there. Finish or abort it first." }
        if chosen.contains(where: desk.needsBranch) { return "It is on no branch: give its work a branch name" }
        if chosen.contains(where: desk.needsMessage) { return "Write a commit message first" }
        if !chosen.isEmpty, !desk.canBringIn(chosen), chosen.allSatisfy({ desk.states[$0.path] != nil && desk.chosen($0).isEmpty }) {
            if chosen.contains(where: { desk.states[$0.path]?.files.isEmpty == false }) { return "No files are chosen" }
            return "Nothing to commit: its branch is in the main project already"
        }
        return nil
    }
}

/// A worktree in the sheet's list: its folder, what is checked out and how much is in it.
private struct WorktreeLine: View {
    let desk: WorktreeDesk
    let worktree: WorktreeRow

    var body: some View {
        let state = desk.states[worktree.path], closed = desk.isClosed(worktree)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(nsImage: WorktreeIcon.small).foregroundStyle(.secondary)
                Text(verbatim: worktree.name).fontWeight(.medium).truncationMode(.middle)
                Spacer(minLength: 4)
                if desk.working?.path == worktree.path {
                    ProgressView().controlSize(.mini)
                } else if desk.problems[worktree.path] != nil {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("Failed")
                } else if desk.results[worktree.path] != nil {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Done")
                }
                if state?.lock != nil { Image(systemName: "lock.fill").foregroundStyle(.secondary).help("Locked").accessibilityLabel("Locked") }
            }
            Text(verbatim: worktree.checkout).foregroundStyle(.secondary).truncationMode(.middle)
            if closed {
                Text("Closed").foregroundStyle(.secondary)
            } else if worktree.prunable {
                Text("folder is gone").foregroundStyle(.orange)
            } else if let state {
                HStack(spacing: 8) {
                    if !state.files.isEmpty { Text("\(state.files.count) uncommitted") }
                    if state.ahead > 0 { Text("\(Int(state.ahead)) commits").help("Not in \(state.base) yet") }
                    if state.files.isEmpty, state.ahead == 0 { Text("nothing new") }
                    Spacer(minLength: 0)
                    TimelineView(.everyMinute) { _ in
                        Text(Date(timeIntervalSince1970: TimeInterval(state.changed)).formatted(.relative(presentation: .numeric, unitsStyle: .narrow)))
                    }
                }
                .foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .font(.callout)
        .lineLimit(1)
        .padding(.vertical, 3)
        .opacity(closed ? 0.6 : 1)
        .help(worktree.path)
        .accessibilityElement(children: .combine)
    }
}

/// What is in one worktree, and how to bring it in.
private struct WorktreeDetail: View {
    /// A file of the list: a path can be both changed and in the branch's commits.
    struct Item: Hashable {
        let path: String
        let committed: Bool
    }

    /// What a diff is of; another one is read when any of it changes.
    struct Shown: Hashable {
        let head: String
        let tree: String
        let item: Item?
    }

    let desk: WorktreeDesk
    let worktree: WorktreeRow
    let state: WorktreeState
    @State private var item: Item?
    @State private var diff: (item: Item, result: Result<FileDiff, Error>)?
    @State private var steps = DiffSteps()

    private var items: [Item] {
        state.files.map { Item(path: $0.path, committed: false) } + state.committed.map { Item(path: $0.path, committed: true) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header.padding(12)
            Divider()
            if items.isEmpty {
                ContentUnavailableView("Nothing new in it", systemImage: "checkmark.circle", description: Text("No uncommitted changes, and \(state.base) has all of its commits."))
                    .frame(maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    files.frame(width: 250)
                    Divider()
                    content.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            WorktreeForm(desk: desk, worktree: worktree, state: state).padding(12)
        }
        .onChange(of: items, initial: true) { _, items in
            if item.map(items.contains) != true { item = items.first }
        }
        .task(id: Shown(head: state.head, tree: state.tree, item: item)) { await load() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: worktree.checkout).font(.headline).textSelection(.enabled)
                if worktree.isCurrent { Text("This window").foregroundStyle(.secondary) }
                Spacer()
                Text(verbatim: worktree.place).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).truncationMode(.middle).help(worktree.path)
            }
            .lineLimit(1)
            Group {
                if let result = desk.results[worktree.path], let branch = result.branch {
                    Label("Brought in: the main project has it as \(branch)", systemImage: "checkmark.circle").foregroundStyle(.primary)
                }
                if state.busy { Label("A merge or rebase is under way there. Finish or abort it first.", systemImage: "exclamationmark.triangle") }
                if let lock = state.lock { Label(lock.isEmpty ? "Locked" : "Locked: \(lock)", systemImage: "lock") }
                if !state.ignored.isEmpty {
                    let names = state.ignored.joined(separator: ", ")
                    Text("Ignored by git, goes with the folder: \(names)").lineLimit(1).truncationMode(.tail).help(state.ignored.prefix(40).joined(separator: "\n"))
                }
            }
            .font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var files: some View {
        List(selection: $item) {
            if !state.files.isEmpty {
                Section {
                    ForEach(state.files, id: \.path) { f in
                        HStack(spacing: 6) {
                            Toggle(isOn: included(f.path)) { Text(verbatim: f.path) }.labelsHidden().toggleStyle(.checkbox)
                            FileRow(path: f.path, oldPath: f.oldPath, kind: f.kind, added: f.added, removed: f.removed)
                        }
                        .tag(Item(path: f.path, committed: false))
                    }
                } header: {
                    Toggle(sources: state.files.map { included($0.path) }, isOn: \.self) {
                        Text("Commit \(desk.chosen(worktree).count) Files")
                    }
                    .toggleStyle(.checkbox)
                }
            }
            if !state.committed.isEmpty {
                Section {
                    // Not by path: one that also has uncommitted changes would be the same row twice.
                    ForEach(state.committed.map { (item: Item(path: $0.path, committed: true), file: $0) }, id: \.item) { item, f in
                        FileRow(path: f.path, oldPath: f.oldPath, kind: f.kind, added: f.added, removed: f.removed)
                            .tag(item)
                    }
                } header: {
                    Text("Committed, not in \(state.base)")
                }
            }
        }
    }

    private func included(_ path: String) -> Binding<Bool> {
        Binding(get: { desk.drafts[worktree.path]?.left.contains(path) != true }, set: {
            if $0 { desk.drafts[worktree.path]?.left.remove(path) } else { desk.drafts[worktree.path, default: .init()].left.insert(path) }
        })
    }

    @ViewBuilder private var content: some View {
        switch diff?.result {
        case let .success(shown)? where diff?.item == item:
            if let item {
                DiffView(diff: shown, path: item.path, row: nil, id: id(item), steps: steps, openInEditor: {
                    guard let repo = desk.model.repo else { return }
                    Editor.open(URL(fileURLWithPath: worktree.path).appending(path: item.path), with: (try? repo.editor()) ?? "")
                }, onHunk: { _, _, _ in }, step: step)
            }
        case let .failure(e)? where diff?.item == item:
            ContentUnavailableView("Can't be read", systemImage: "exclamationmark.triangle", description: Text(verbatim: e.message))
        default:
            Color.clear
        }
    }

    private func id(_ item: Item) -> String { "\(worktree.path) \(item.committed) \(item.path)" }

    /// The next change in this file, else the first of the next file; backwards the other way round.
    private func step(_ direction: Int) {
        steps.takeFocus()
        if steps.go(direction) { return }
        guard let i = items.firstIndex(where: { $0 == item }), items.indices.contains(i + direction) else { NSSound.beep(); return }
        steps.entering = (id(items[i + direction]), direction)
        item = items[i + direction]
    }

    private func load() async {
        guard let repo = desk.model.repo, let item,
              let file = (item.committed ? state.committed : state.files).first(where: { $0.path == item.path }) else { return }
        let result = await Task.detached { [state] in Result { try repo.worktreeFileDiff(seen: state, file: file, committed: item.committed) } }.value
        if !Task.isCancelled { diff = (item, result) }
    }
}

/// Branch, message and what becomes of the folder, for one worktree.
private struct WorktreeForm: View {
    let desk: WorktreeDesk
    let worktree: WorktreeRow
    let state: WorktreeState

    var body: some View {
        @Bindable var desk = desk
        VStack(alignment: .leading, spacing: 10) {
            if let problem = desk.problems[worktree.path] { WorktreeProblem(text: problem) }
            WorktreeFields(desk: desk, worktree: worktree)
            HStack {
                Toggle("Close the worktree afterwards", isOn: worktree.isCurrent ? .constant(false) : $desk.closes)
                    .disabled(worktree.isCurrent)
                    .help(worktree.isCurrent ? "This window shows it. Close it from another worktree's window." : "Remove its folder once the commit is on the branch")
                Spacer()
                WorktreeWriter(desk: desk, worktrees: [worktree])
            }
        }
        .disabled(desk.working != nil)
    }
}

private struct WorktreeProblem: View {
    let text: String

    var body: some View {
        ScrollView {
            Label(text, systemImage: "exclamationmark.triangle").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 80)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The new branch's name and the commit's message.
private struct WorktreeFields: View {
    let desk: WorktreeDesk
    let worktree: WorktreeRow

    var body: some View {
        let draft = Binding(get: { desk.drafts[worktree.path] ?? .init() }, set: { desk.drafts[worktree.path] = $0 })
        Grid(alignment: .leadingFirstTextBaseline, verticalSpacing: 8) {
            GridRow {
                Text("Branch").foregroundStyle(.secondary)
                TextField("Branch", text: draft.branch, prompt: worktree.branch.map { Text("\($0) (type another name for a new branch)") } ?? Text("New branch, e.g. agent/fix-login"))
            }
            if !desk.chosen(worktree).isEmpty {
                GridRow {
                    Text("Commit Message").foregroundStyle(.secondary)
                    TextField("Commit Message", text: draft.message, prompt: Text(verbatim: ""), axis: .vertical)
                        .lineLimit(1...4)
                        .disabled(desk.writing[worktree.path] != nil)
                }
            }
        }
        .textFieldStyle(.roundedBorder)
        .labelsHidden()
    }
}

/// Has an agent write the messages.
private struct WorktreeWriter: View {
    let desk: WorktreeDesk
    let worktrees: [WorktreeRow]

    var body: some View {
        if worktrees.contains(where: { desk.writing[$0.path] != nil }) {
            ProgressView().controlSize(.small)
            Text("Writing…").foregroundStyle(.secondary)
            Button("Stop") { desk.stopWriting(worktrees) }
        } else {
            // For several, only those without a message.
            let open = worktrees.count == 1 ? worktrees.filter { !desk.chosen($0).isEmpty } : worktrees.filter(desk.needsMessage)
            Button("Write with AI", systemImage: "sparkles") { desk.write(open) }
                .disabled(desk.model.aiBlocker != nil || open.isEmpty)
                .help(desk.model.aiBlocker ?? String(localized: "Have an agent write the commit message from the chosen files"))
        }
    }
}

/// Several worktrees at once: each keeps its own branch and gets its own commit.
private struct WorktreeBatch: View {
    let desk: WorktreeDesk
    let worktrees: [WorktreeRow]

    var body: some View {
        @Bindable var desk = desk
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Each keeps its own branch and gets its own commit. One that fails doesn't stop the others.").foregroundStyle(.secondary)
                    ForEach(worktrees, id: \.path) { w in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(verbatim: w.name).font(.headline)
                                Text(verbatim: w.checkout).foregroundStyle(.secondary)
                                Spacer()
                                if let s = desk.states[w.path], !s.files.isEmpty {
                                    Text("\(desk.chosen(w).count) of \(s.files.count) files").foregroundStyle(.secondary).monospacedDigit()
                                }
                            }
                            .lineLimit(1)
                            if let problem = desk.problems[w.path] { WorktreeProblem(text: problem) }
                            if desk.isClosed(w) {
                                Label("Closed", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                            } else if w.prunable {
                                Text("folder is gone").foregroundStyle(.secondary)
                            } else if desk.states[w.path] != nil {
                                WorktreeFields(desk: desk, worktree: w)
                            }
                        }
                        .padding(12)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                .padding(16)
            }
            Divider()
            HStack {
                Toggle("Close the worktrees afterwards", isOn: $desk.closes)
                Spacer()
                WorktreeWriter(desk: desk, worktrees: worktrees)
            }
            .padding(12)
        }
        .disabled(desk.working != nil)
    }
}

/// A closed worktree: where its work is now, and what can come next.
private struct WorktreeOutcome: View {
    let desk: WorktreeDesk
    let result: WorktreeResult
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let model = desk.model
        let branch = model.branches.first { !$0.remote && $0.name == result.branch }
        ContentUnavailableView {
            Label("The worktree is closed", systemImage: "checkmark.circle")
        } description: {
            if let name = result.branch {
                if result.committed { Text("Its changes are committed on \(name), in the main project.") } else { Text("Its branch \(name) is still here.") }
            }
            Text("⌥⌘Z brings it back.")
        } actions: {
            if let branch {
                VStack { // side by side they are wider than the sheet
                    Button("Checkout") { next { model.checkout(branch) } }.disabled(branch.isHead)
                    Button("Merge \(branch.name) into \(model.branch)") { next { model.perform { try $0.merge(branch: branch.name) } } }
                        .disabled(branch.isHead || model.operation != nil)
                    Button("Open Pull Request…") {
                        next { if branch.isHead { model.openingPullRequest = true } else { model.checkout(branch) { model.openingPullRequest = true } } }
                    }
                    .help("Checks the branch out first")
                    .disabled(model.operation != nil)
                }
            }
        }
        .disabled(desk.working != nil)
    }

    /// Once the sheet is gone: the window can't show another one, or an alert, before that.
    private func next(_ step: @escaping @MainActor () -> Void) {
        desk.model.afterWorktrees = step
        dismiss()
    }
}
