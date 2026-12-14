import AppKit
import GraftCore
import SwiftUI

@main
struct GraftApp: App {
    init() {
        // Needed when launched via `swift run` without an .app bundle.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate()
    }

    var body: some Scene {
        // One repository (or worktree) per window; macOS merges windows into tabs on request.
        // A window opened without a path (first launch, ⌘N) shows the last repository.
        WindowGroup(for: String.self) { $path in RepoView(path: path) }
            .commands { RepositoryCommands() }
        Settings { SettingsView() }
    }
}

/// What the history list has selected: the working tree, or one commit.
enum HistorySelection: Hashable {
    case uncommitted
    case commit(String)
}

/// Receives watcher callbacks on a background thread and hops to the main actor.
final class WatchBridge: RepoObserver, @unchecked Sendable {
    private weak var model: RepoModel?
    init(model: RepoModel) { self.model = model }

    func onChange(event: ChangeEvent) {
        Task { @MainActor [weak model] in
            switch event {
            case .worktree: model?.refreshStatus()
            case .refs: model?.refresh()
            }
        }
    }
}

@MainActor @Observable
final class RepoModel {
    nonisolated static let logPage: UInt32 = 500

    var repo: RepoHandle?
    var branch = ""
    var rows: [ChangeRow] = []
    var log: [LogRow] = []
    var selected: ChangeRow? { didSet { if selected != oldValue { loadDiff() } } }
    var history: HistorySelection = .uncommitted { didSet { if history != oldValue { loadCommit() } } }
    var commit: CommitDetail?
    var commitFiles: [FileChange] = []
    var commitFile: FileChange? { didSet { if commitFile != oldValue { loadCommitDiff() } } }
    var commitDiff: FileDiff?
    /// Bumped on every commit selection, so answers for a commit left behind (fast ↑/↓) are dropped.
    private var commitGeneration = 0
    var diff: FileDiff?
    var undoLabel: String?
    var checkpoints: [Checkpoint] = []
    var branches: [BranchRow] = []
    var tags: [TagRow] = []
    /// Which refs the history walks; remembered across launches.
    var scope: LogScope = LogScope(stored: UserDefaults.standard.string(forKey: "historyScope")) {
        didSet {
            UserDefaults.standard.set(scope.stored, forKey: "historyScope")
            if scope != oldValue { refresh(); search() }
        }
    }
    /// Toolbar search: filters the sidebar and replaces the history with matching commits.
    var query = "" { didSet { if query != oldValue { reading = false; search() } } }
    /// True while the user works below the history (file list, diff, commit box): the history then
    /// shrinks to a few rows so the code gets the room. Focusing the history brings it back.
    var reading = false
    /// Matching commits while searching; nil shows the full history.
    var results: [LogRow]?
    private var searchTask: Task<Void, Never>?
    /// The Open Repository panel (toolbar-less: ⌘O and the Repository menu).
    var picking = false
    /// Name of the running network operation, if any.
    var busy: String?
    /// AI agents installed on this machine (looked up once, off the main thread).
    var agents: [AgentKind] = []
    /// Merge / rebase / cherry-pick / revert in progress.
    var operation: OperationState?
    var worktrees: [WorktreeRow] = []
    /// `git config graft.ai` for this repository.
    var aiEnabled = true
    /// AI proposals per conflicted file, waiting for the user's review.
    var proposals: [String: [Proposal]] = [:]
    /// Files the agent is working on right now.
    var proposing: Set<String> = []
    var preferredAgentName: String {
        get { UserDefaults.standard.string(forKey: "preferredAgent") ?? "Claude" }
        set { UserDefaults.standard.set(newValue, forKey: "preferredAgent") }
    }

    var preferredAgent: AgentKind? { agents.first { $0.name == preferredAgentName } ?? agents.first }

    /// Why AI buttons are disabled, or nil when they work.
    var aiBlocker: String? {
        if !aiEnabled { return "AI is off for this repository (Repository ▸ Allow AI in This Repository)" }
        if agents.isEmpty { return "Install Claude Code or the Codex CLI to use AI" }
        return nil
    }
    /// Repository can't be read at all: replaces the content.
    var error: String?
    /// An operation failed (git's own message): shown as an alert.
    var alert: String?
    private var logLoading = false
    private var logDone = false

    func open(_ path: String) {
        do {
            let repo = try RepoHandle.open(path: path)
            self.repo = repo
            UserDefaults.standard.set(path, forKey: "lastRepo")
            refresh()
            try repo.watch(observer: WatchBridge(model: self))
            if UserDefaults.standard.object(forKey: "maintenance") as? Bool ?? true {
                Task.detached(priority: .background) { _ = try? repo.maintain() }
            }
            if agents.isEmpty {
                Task.detached {
                    let found = availableAgents()
                    await MainActor.run { self.agents = found }
                }
            }
        } catch { self.error = error.message }
    }

    func refresh() {
        guard let repo else { return }
        let scope = scope
        Task.detached {
            let result = Result { (try repo.headName(), try repo.status(), try repo.log(skip: 0, limit: Self.logPage, scope: scope)) }
            let tags = (try? repo.tags()) ?? []
            let undo = repo.undoLabel()
            let checkpoints = (try? repo.checkpoints()) ?? []
            let branches = (try? repo.branches()) ?? []
            let operation = try? repo.operationState()
            let worktrees = (try? repo.worktrees()) ?? []
            let aiEnabled = (try? repo.aiEnabled()) ?? true
            await MainActor.run {
                self.aiEnabled = aiEnabled
                self.operation = operation
                self.worktrees = worktrees
                if operation == nil { self.proposals = [:] }
                self.undoLabel = undo
                self.checkpoints = checkpoints
                self.branches = branches
                self.tags = tags
                switch result {
                case let .success((branch, rows, log)):
                    self.branch = branch; self.rows = rows; self.log = log; self.error = nil
                    self.logDone = log.count < Self.logPage
                    self.reselect(in: rows)
                case let .failure(e): self.error = e.message
                }
            }
        }
    }

    /// Runs a write off the main thread; a failure becomes an alert. Refreshes afterwards
    /// (the watcher would too, but this keeps undo state and checkpoints in sync immediately).
    func perform(_ work: @escaping @Sendable (RepoHandle) throws -> Void, then success: (@MainActor () -> Void)? = nil) {
        guard let repo else { return }
        Task.detached {
            do {
                try work(repo)
                await MainActor.run { success?() }
            } catch { await MainActor.run { self.alert = error.message } }
            await MainActor.run { self.refresh() }
        }
    }

    /// Network operation: shows `label` with a spinner and blocks a second one until it finishes.
    func sync(_ label: String, _ work: @escaping @Sendable (RepoHandle) throws -> Void) {
        guard busy == nil, let repo else { return }
        busy = label
        Task.detached {
            do { try work(repo) } catch { await MainActor.run { self.alert = error.message } }
            await MainActor.run {
                self.busy = nil
                self.refresh()
            }
        }
    }

    /// Worktree-only change: status and the open diff; history and branch can't have moved.
    func refreshStatus() {
        guard let repo else { return }
        Task.detached {
            let rows = try? repo.status()
            let operation = try? repo.operationState()
            await MainActor.run {
                guard let rows else { return }
                self.rows = rows
                self.operation = operation
                self.reselect(in: rows)
            }
        }
    }

    /// Keeps the open file across refreshes. After staging, the same file moves to the other side:
    /// follow it while its own side has nothing left.
    private func reselect(in rows: [ChangeRow]) {
        guard let s = selected else { selected = rows.first; return } // show something right away
        if rows.contains(s) { loadDiff(); return }
        // Same file and side with new line counts, else the file on the other side.
        selected = rows.first { $0.path == s.path && $0.staged == s.staged } ?? rows.first { $0.path == s.path }
    }

    func toggleStage(_ row: ChangeRow) {
        perform { row.staged ? try $0.unstage(paths: [row.path]) : try $0.stage(paths: [row.path]) }
    }

    func stageAll(_ rows: [ChangeRow], staged: Bool) {
        let paths = rows.map(\.path)
        perform { staged ? try $0.unstage(paths: paths) : try $0.stage(paths: paths) }
    }

    func discard(_ rows: [ChangeRow]) {
        perform { try $0.discard(rows: rows) }
    }

    func applyHunk(_ hunk: Hunk, lines: [UInt32]?, action: HunkAction) {
        guard let row = selected else { return }
        perform { try $0.applyHunk(row: row, hunk: hunk, lines: lines, action: action) }
    }

    func loadCommit() {
        commitGeneration += 1
        let generation = commitGeneration
        guard let repo, case let .commit(id) = history else {
            (commit, commitFiles, commitFile, commitDiff) = (nil, [], nil, nil)
            return
        }
        Task.detached {
            let detail = try? repo.commitDetail(id: id)
            let files = (try? repo.commitFiles(id: id)) ?? []
            await MainActor.run {
                guard generation == self.commitGeneration else { return }
                (self.commit, self.commitFiles) = (detail, files)
                self.commitFile = files.first
                if files.isEmpty { self.commitDiff = nil }
            }
        }
    }

    func loadCommitDiff() {
        guard let repo, case let .commit(id) = history, let file = commitFile else { commitDiff = nil; return }
        let generation = commitGeneration
        Task.detached {
            let diff = try? repo.commitFileDiff(id: id, file: file)
            await MainActor.run {
                if generation == self.commitGeneration, self.commitFile == file { self.commitDiff = diff }
            }
        }
    }

    /// Waits for a short typing pause, then searches off the main thread; newer queries win.
    private func search() {
        searchTask?.cancel()
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, let repo else { results = nil; return }
        let scope = scope
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let found = await Task.detached { (try? repo.searchCommits(query: q, scope: scope, limit: 1000)) ?? [] }.value
            if !Task.isCancelled { results = found }
        }
    }

    /// Selects a commit (from the sidebar, a parent link, a search result).
    func reveal(_ id: String) {
        reading = false
        history = .commit(id)
    }

    func loadDiff() {
        guard let repo, let row = selected, row.kind != .conflicted else { diff = nil; return }
        Task.detached {
            let diff = try? repo.diffFile(row: row)
            await MainActor.run { if self.selected == row { self.diff = diff } }
        }
    }

    /// Asks `agent` for proposals for each file, at most 4 at a time. Nothing is resolved until
    /// the user reviews a file and clicks Resolve File.
    func propose(_ paths: [String], with agent: AgentKind) {
        guard let repo else { return }
        let todo = paths.filter { !proposing.contains($0) }
        proposing.formUnion(todo)
        Task.detached {
            await withTaskGroup(of: Void.self) { group in
                for (i, path) in todo.enumerated() {
                    if i >= 4 { await group.next() }
                    group.addTask {
                        let result = Result { try repo.proposeResolutions(path: path, agent: agent) }
                        await MainActor.run {
                            self.proposing.remove(path)
                            switch result {
                            case let .success(p): self.proposals[path] = p
                            case let .failure(e): self.alert = "\(path): \(e.message)"
                            }
                        }
                    }
                }
            }
        }
    }

    func loadMoreLog() {
        guard let repo, !logLoading, !logDone else { return }
        logLoading = true
        let skip = UInt32(log.count)
        let scope = scope
        Task.detached {
            let page = (try? repo.log(skip: skip, limit: Self.logPage, scope: scope)) ?? []
            await MainActor.run {
                if self.log.count == skip { self.log += page } // ignore if a refresh replaced the log meanwhile
                self.logDone = page.count < Self.logPage
                self.logLoading = false
            }
        }
    }
}

struct RepoView: View {
    let path: String?
    @State private var model = RepoModel()
    @State private var addingWorktree = false
    /// History list height above the detail pane; dragged with the handle between them.
    @AppStorage("historyHeight") private var historyHeight = 260.0
    /// Shrink the history while a diff or the commit box is in use (toggle in the history bar).
    @AppStorage("autoHistory") private var autoHistory = true
    /// Hides the history so files and diff get the whole window (⌥⌘↩).
    @State private var focusDetail = false
    /// Non-nil while the New Branch sheet is open; the inner value is the start point (nil = HEAD).
    @State private var newBranchStart: String??

    var body: some View {
        NavigationSplitView {
            List {
                if model.repo != nil {
                    BranchList(model: model) { newBranchStart = .some($0) }
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 220)
        } detail: {
            content
                .navigationTitle(model.repo.map { URL(fileURLWithPath: $0.workdir()).lastPathComponent } ?? "Graft")
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        BranchMenu(model: model) { newBranchStart = .some(nil) }
                            .disabled(model.repo == nil)
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        if let busy = model.busy {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text(busy).foregroundStyle(.secondary)
                            }
                        }
                        ControlGroup {
                            Button("Fetch", systemImage: "arrow.triangle.2.circlepath") { model.sync("Fetching…") { try $0.fetch() } }
                                .help("Fetch all remotes (⇧⌘F)")
                                .keyboardShortcut("f", modifiers: [.command, .shift])
                            Button("Pull", systemImage: "arrow.down") { model.sync("Pulling…") { try $0.pull() } }
                                .help("Pull the current branch (⇧⌘L)")
                                .keyboardShortcut("l", modifiers: [.command, .shift])
                            Menu {
                                Button("Force Push (with lease)") { model.sync("Pushing…") { try $0.push(force: true) } }
                            } label: {
                                Label("Push", systemImage: "arrow.up")
                            } primaryAction: {
                                model.sync("Pushing…") { try $0.push(force: false) }
                            }
                            .help("Push the current branch (⇧⌘P)")
                            .keyboardShortcut("p", modifiers: [.command, .shift])
                        }
                        .disabled(model.repo == nil || model.busy != nil)
                        Button("Undo", systemImage: "arrow.uturn.backward") { model.perform { _ = try $0.undo() } }
                            .keyboardShortcut("z", modifiers: [.command, .option])
                            .help(model.undoLabel.map { "Undo \($0) (⌥⌘Z)" } ?? "Nothing to undo")
                            .disabled(model.undoLabel == nil)
                        Menu("Checkpoints", systemImage: "camera.metering.center.weighted") {
                            Button("Create Checkpoint") {
                                let label = "Checkpoint \(Date().formatted(date: .omitted, time: .shortened))"
                                model.perform { _ = try $0.createCheckpoint(label: label) }
                            }
                            .keyboardShortcut("k", modifiers: [.command, .shift])
                            if !model.checkpoints.isEmpty {
                                Section("Restore working tree to…") {
                                    ForEach(model.checkpoints, id: \.id) { cp in
                                        Button("\(cp.label) — \(Date(timeIntervalSince1970: TimeInterval(cp.time)).formatted(.relative(presentation: .named)))") {
                                            model.perform { try $0.restoreCheckpoint(id: cp.id) }
                                        }
                                    }
                                }
                            }
                        }
                        .help("Snapshot the working tree before letting an agent loose (⇧⌘K)")
                        .disabled(model.repo == nil)
                        WorktreeMenu(model: model) { addingWorktree = true }
                            .disabled(model.repo == nil)
                    }
                }
        }
        .searchable(text: $model.query, placement: .toolbar, prompt: "Branches, commits, authors, hashes")
        .background { // ⌘1 uncommitted changes, ⌘2 HEAD commit, ⌥⌘↩ focus, ⇧⌘N new branch
            Button("") { model.history = .uncommitted }.keyboardShortcut("1").hidden()
            Button("") { if let head = model.log.first(where: \.isHead) { model.history = .commit(head.id) } }
                .keyboardShortcut("2").hidden()
            Button("") { withAnimation(.snappy) { focusDetail.toggle() } }
                .keyboardShortcut(.return, modifiers: [.command, .option]).hidden()
            Button("") { newBranchStart = .some(nil) }.keyboardShortcut("n", modifiers: [.command, .shift]).hidden()
            Button("") { model.picking = true }.keyboardShortcut("o").hidden()
            Button("") { model.refresh() }.keyboardShortcut("r").hidden()
        }
        .sheet(isPresented: Binding(get: { newBranchStart != nil }, set: { if !$0 { newBranchStart = nil } })) {
            let start = newBranchStart ?? nil
            NewBranchSheet(start: start) { name, checkout in
                model.perform { try $0.createBranch(name: name, start: start, checkout: checkout) }
            }
        }
        .alert("Git", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("OK") { model.alert = nil }
        } message: {
            Text(model.alert ?? "")
        }
        .fileImporter(isPresented: $model.picking, allowedContentTypes: [.folder]) { result in
            if case let .success(url) = result { model.open(url.path) }
        }
        .onAppear {
            if let p = path ?? UserDefaults.standard.string(forKey: "lastRepo") { model.open(p) }
        }
        .sheet(isPresented: $addingWorktree) { NewWorktreeSheet(model: model) }
        .focusedSceneValue(\.repoModel, model)
    }

    @ViewBuilder private var content: some View {
        if let error = model.error {
            ContentUnavailableView("Can't read repository", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
        } else if model.repo == nil {
            ContentUnavailableView {
                Label("No Repository", systemImage: "externaldrive.badge.questionmark")
            } actions: {
                Button("Open Repository…") { model.picking = true }
            }
        } else {
            let compact = autoHistory && model.reading
            VStack(spacing: 0) {
                if !focusDetail {
                    VStack(spacing: 0) {
                        HistoryBar(model: model)
                        LogView(rows: model.results ?? model.log, uncommitted: model.rows.count, selection: model.history,
                                compact: compact, loadMore: model.results == nil ? model.loadMoreLog : {},
                                onFocus: { model.reading = false }) { model.history = $0 }
                    }
                    // Never taller than its rows: a young repo doesn't leave a blank panel.
                    .frame(height: min(compact ? 150 : historyHeight,
                                       CGFloat((model.results ?? model.log).count + 1) * LogView.Coordinator.rowHeight + 66))
                    .glassPanel()
                    SplitHandle(value: $historyHeight, axis: .vertical, range: 120...900) { model.reading = false }
                }
                if let op = model.operation { OperationBanner(model: model, state: op).glassPanel().padding(.bottom, 8) }
                DetailPane(model: model)
            }
            .animation(.snappy(duration: 0.25), value: compact)
            .padding([.horizontal, .bottom], 10)
            .padding(.top, 4)
            .background { WindowBackdrop().ignoresSafeArea() }
        }
    }
}

extension LogScope {
    init(stored: String?) {
        self = switch stored { case "local": .local; case "current": .current; default: .all }
    }

    var stored: String {
        switch self { case .all: "all"; case .local: "local"; case .current: "current" }
    }
}

extension ChangeKind {
    var letter: String {
        switch self {
        case .added: "A"
        case .modified: "M"
        case .deleted: "D"
        case .renamed: "R"
        case .typeChange: "T"
        case .untracked: "?"
        case .conflicted: "!"
        }
    }

    var symbol: String {
        switch self {
        case .added: "plus.circle.fill"
        case .modified: "pencil.circle.fill"
        case .deleted: "minus.circle.fill"
        case .renamed: "arrow.right.circle.fill"
        case .typeChange: "questionmark.circle.fill"
        case .untracked: "circle.dashed"
        case .conflicted: "exclamationmark.triangle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .added, .untracked: .green
        case .modified, .renamed, .typeChange: .orange
        case .deleted: .red
        case .conflicted: .yellow
        }
    }
}

extension Error {
    /// git's own message for core errors, instead of the enum's debug description.
    var message: String {
        switch self as? CoreError {
        case let .Git(msg)?, let .Locked(msg)?, let .Agent(msg)?: msg
        case nil: localizedDescription
        }
    }
}

extension AgentKind {
    var name: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case let .custom(command): URL(fileURLWithPath: command).lastPathComponent
        }
    }
}
