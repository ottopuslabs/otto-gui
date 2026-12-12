import AppKit
import StrandCore
import SwiftUI

@main
struct StrandApp: App {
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

enum Pane: Hashable { case changes, history }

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
    var diff: FileDiff?
    var undoLabel: String?
    var checkpoints: [Checkpoint] = []
    var branches: [BranchRow] = []
    /// Name of the running network operation, if any.
    var busy: String?
    /// AI agents installed on this machine (looked up once, off the main thread).
    var agents: [AgentKind] = []
    /// Merge / rebase / cherry-pick / revert in progress.
    var operation: OperationState?
    var worktrees: [WorktreeRow] = []
    /// `git config strand.ai` for this repository.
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
        Task.detached {
            let result = Result { (try repo.headName(), try repo.status(), try repo.log(skip: 0, limit: Self.logPage)) }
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
        guard let s = selected else { return }
        if rows.contains(s) { loadDiff(); return }
        selected = rows.first { $0.path == s.path }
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
        Task.detached {
            let page = (try? repo.log(skip: skip, limit: Self.logPage)) ?? []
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
    @State private var picking = false
    @State private var pane: Pane = .changes
    /// Non-nil while the New Branch sheet is open; the inner value is the start point (nil = HEAD).
    @State private var newBranchStart: String??

    var body: some View {
        NavigationSplitView {
            List(selection: $pane) {
                if model.repo != nil {
                    Section("Workspace") {
                        Label("Changes", systemImage: "square.and.pencil").badge(model.rows.count).tag(Pane.changes)
                        Label("History", systemImage: "clock.arrow.circlepath").tag(Pane.history)
                    }
                    BranchList(model: model) { newBranchStart = .some($0) }
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 220)
        } detail: {
            content
                .navigationTitle(model.repo.map { URL(fileURLWithPath: $0.workdir()).lastPathComponent } ?? "Strand")
                .navigationSubtitle(model.branch)
                .toolbar {
                    Button("Open", systemImage: "folder.badge.plus") { picking = true }
                        .keyboardShortcut("o")
                    Button("Refresh", systemImage: "arrow.clockwise") { model.refresh() }
                        .keyboardShortcut("r")
                        .disabled(model.repo == nil)
                    if let busy = model.busy {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(busy).foregroundStyle(.secondary)
                        }
                    }
                    Button("Fetch", systemImage: "arrow.triangle.2.circlepath") { model.sync("Fetching…") { try $0.fetch() } }
                        .help("Fetch all remotes (⇧⌘F)")
                        .keyboardShortcut("f", modifiers: [.command, .shift])
                        .disabled(model.repo == nil || model.busy != nil)
                    Button("Pull", systemImage: "arrow.down.circle") { model.sync("Pulling…") { try $0.pull() } }
                        .help("Pull the current branch (⇧⌘L)")
                        .keyboardShortcut("l", modifiers: [.command, .shift])
                        .disabled(model.repo == nil || model.busy != nil)
                    Menu {
                        Button("Force Push (with lease)") { model.sync("Pushing…") { try $0.push(force: true) } }
                    } label: {
                        Label("Push", systemImage: "arrow.up.circle")
                    } primaryAction: {
                        model.sync("Pushing…") { try $0.push(force: false) }
                    }
                    .help("Push the current branch (⇧⌘P)")
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(model.repo == nil || model.busy != nil)
                    WorktreeMenu(model: model) { addingWorktree = true }
                        .disabled(model.repo == nil)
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
                }
        }
        .background { // ⌘1 / ⌘2 switch panes, ⇧⌘N new branch
            Button("") { pane = .changes }.keyboardShortcut("1").hidden()
            Button("") { pane = .history }.keyboardShortcut("2").hidden()
            Button("") { newBranchStart = .some(nil) }.keyboardShortcut("n", modifiers: [.command, .shift]).hidden()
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
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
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
                Button("Open Repository…") { picking = true }
            }
        } else if pane == .history {
            LogView(rows: model.log, loadMore: model.loadMoreLog)
        } else {
            VStack(spacing: 0) {
                if let op = model.operation { OperationBanner(model: model, state: op) }
                changesSplit
            }
        }
    }

    private var changesSplit: some View {
        HSplitView {
            VStack(spacing: 0) {
                List(selection: $model.selected) {
                    section("Staged", model.rows.filter(\.staged))
                    section("Changes", model.rows.filter { !$0.staged })
                }
                Divider()
                CommitBox(model: model)
            }
            .frame(minWidth: 240, idealWidth: 300, maxWidth: 440)
            Group {
                if let row = model.selected, row.kind == .conflicted {
                    ConflictView(model: model, path: row.path).id(row.path)
                } else if let diff = model.diff, let row = model.selected {
                    DiffView(diff: diff, row: row) { model.applyHunk($0, lines: $1, action: $2) }
                } else if model.rows.isEmpty {
                    ContentUnavailableView("Working tree clean", systemImage: "checkmark.circle")
                } else {
                    ContentUnavailableView("Select a file", systemImage: "doc.text.magnifyingglass")
                }
            }
            .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func section(_ title: String, _ rows: [ChangeRow]) -> some View {
        if !rows.isEmpty {
            let staged = rows[0].staged
            Section {
                ForEach(rows, id: \.self) { row in
                    Label(row.path, systemImage: row.kind.symbol)
                        .foregroundStyle(row.kind.tint, .primary)
                        .tag(row)
                        .contextMenu {
                            Button(staged ? "Unstage" : "Stage") { model.toggleStage(row) }
                            if !staged {
                                Divider()
                                Button("Discard Changes", role: .destructive) { model.discard([row]) }
                            }
                        }
                        .simultaneousGesture(TapGesture(count: 2).onEnded { model.toggleStage(row) })
                }
            } header: {
                HStack {
                    Text("\(title) (\(rows.count))")
                    Spacer()
                    Button(staged ? "Unstage All" : "Stage All") { model.stageAll(rows, staged: staged) }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
            }
        }
    }
}

extension ChangeKind {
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
